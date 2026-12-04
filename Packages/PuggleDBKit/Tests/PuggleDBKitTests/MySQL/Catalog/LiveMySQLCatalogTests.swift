import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog against every live server the run started, as `admin`, in scratch databases of its own: everything made
/// is read back, the explorer walks it, `scriptObjects` remakes it with its rows in a fresh database, and every ALTER
/// algorithm the planner picks is run (after checking that the next faster one is refused).
///
/// A server with the binary log on refuses stored functions (1419), and triggers too on some versions, to an account
/// without SUPER unless `log_bin_trust_function_creators` is on; those parts are left out when the server refuses them.
/// The test servers’ `admin` may make them everywhere: the Aurora-like servers keep no binary log, as Aurora doesn’t,
/// and the community servers’ `admin` has SUPER.
@Suite("Live: MySQL catalog", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLCatalogTests {
    static let servers = MySQLLive.Server.allCases

    /// What the fixture made: some servers refuse functions and triggers to `admin`.
    struct Made: Sendable {
        var function = false
        var trigger = false
    }

    /// Makes the fixture objects in `database`.
    static func makeFixture(_ session: any MySQLSession, database: String) async throws -> Made {
        let statements = [
            "CREATE TABLE parent (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, code VARCHAR(10) NOT NULL, UNIQUE KEY uq_code (code)) COMMENT 'it''s a parent'",
            """
            CREATE TABLE kid (
              id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
              parent_id INT NULL,
              name VARCHAR(40) CHARACTER SET latin1 COLLATE latin1_swedish_ci DEFAULT 'it''s \\\\ x' COMMENT 'name ''q''',
              price DECIMAL(10,2) NOT NULL DEFAULT 0.00,
              flags BIT(4) DEFAULT b'0101',
              bin VARBINARY(8) DEFAULT 0x616263,
              made DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
              touched TIMESTAMP NULL ON UPDATE CURRENT_TIMESTAMP,
              r DOUBLE DEFAULT (rand() * 2),
              label VARCHAR(20) DEFAULT (concat('a','''b')),
              doc JSON DEFAULT (json_object('k','v')),
              status ENUM('new','it''s done') NOT NULL DEFAULT 'new',
              tags SET('a','b','c') DEFAULT 'a,b',
              full_name VARCHAR(90) GENERATED ALWAYS AS (concat(name,' ',status)) VIRTUAL,
              total DECIMAL(12,2) AS (price * 2) STORED,
              secret INT INVISIBLE DEFAULT 7,
              g POINT NOT NULL SRID 4326,
              yr YEAR,
              PRIMARY KEY (id),
              KEY idx_name_prefix (name(10) DESC, price),
              KEY idx_fn ((lower(label))),
              FULLTEXT KEY ft_name (name),
              SPATIAL KEY sp_g (g),
              KEY idx_invis (yr) INVISIBLE COMMENT 'hidden ''one''',
              CONSTRAINT fk_parent FOREIGN KEY (parent_id) REFERENCES parent (id) ON DELETE SET NULL ON UPDATE CASCADE,
              CONSTRAINT chk_price CHECK (price >= 0 AND name <> 'it''s'),
              CONSTRAINT chk_off CHECK (yr > 1900) NOT ENFORCED
            ) ENGINE=InnoDB STATS_PERSISTENT=1 COMMENT='kid table' AUTO_INCREMENT=100
            """,
            "CREATE TABLE part (id INT NOT NULL, yr INT NOT NULL, PRIMARY KEY (id, yr)) PARTITION BY RANGE (yr) (PARTITION p2019 VALUES LESS THAN (2020) COMMENT 'old', PARTITION pmax VALUES LESS THAN MAXVALUE)",
            "CREATE TABLE plain (a INT, b TEXT) ENGINE=MyISAM",
            "CREATE TABLE loop_a (id INT NOT NULL PRIMARY KEY, b_id INT)",
            "CREATE TABLE loop_b (id INT NOT NULL PRIMARY KEY, a_id INT, CONSTRAINT fk_b_a FOREIGN KEY (a_id) REFERENCES loop_a (id))",
            "ALTER TABLE loop_a ADD CONSTRAINT fk_a_b FOREIGN KEY (b_id) REFERENCES loop_b (id)",
            "CREATE VIEW v_kid AS SELECT k.id, k.name, p.code FROM kid k JOIN parent p ON p.id = k.parent_id WHERE k.name <> 'x''y'",
            "CREATE VIEW v_v AS SELECT id FROM v_kid WITH CHECK OPTION",
            "CREATE PROCEDURE p_kids(IN pid INT, OUT n BIGINT, INOUT s VARCHAR(20)) SQL SECURITY INVOKER BEGIN SELECT COUNT(*) INTO n FROM kid WHERE parent_id = pid; SET s = concat(s, '!'); END",
            "CREATE EVENT ev_cleanup ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' ON COMPLETION PRESERVE DISABLE COMMENT 'nightly' DO DELETE FROM kid WHERE price < 0",
            "INSERT INTO parent (code) VALUES ('a'), ('b''s')",
            "INSERT INTO kid (parent_id, name, price, flags, bin, doc, status, tags, secret, g, yr) VALUES (1, 'Ann \\\\ \"q\"', 10.50, b'1010', 0x00FF10, '{\"a\": [1, 2]}', 'it''s done', 'a,c', 9, ST_GeomFromText('POINT(1 2)', 4326), 2024), (NULL, NULL, 0, NULL, NULL, NULL, 'new', '', NULL, ST_GeomFromText('POINT(3 4)', 4326), NULL)",
            "INSERT INTO part VALUES (1, 2018), (2, 2025)",
            "INSERT INTO loop_a VALUES (1, NULL)",
            "INSERT INTO loop_b VALUES (1, 1)",
            "UPDATE loop_a SET b_id = 1",
        ]
        for statement in statements { _ = try await session.execute(statement, in: database) }
        var made = Made()
        do {
            _ = try await session.execute("CREATE FUNCTION f_double(x INT) RETURNS INT DETERMINISTIC COMMENT 'doubles' RETURN x * 2", in: database)
            _ = try await session.execute("CREATE VIEW v_fn AS SELECT f_double(id) AS d FROM parent", in: database)
            made.function = true
        } catch let error where MySQLCatalogErrors.number(error) == 1419 {}
        do {
            _ = try await session.execute("CREATE TRIGGER trg_kid_bi BEFORE INSERT ON kid FOR EACH ROW BEGIN SET NEW.name = trim(NEW.name); END", in: database)
            _ = try await session.execute("CREATE TRIGGER trg_kid_bi2 BEFORE INSERT ON kid FOR EACH ROW FOLLOWS trg_kid_bi SET NEW.price = abs(NEW.price)", in: database)
            made.trigger = true
        } catch let error where MySQLCatalogErrors.number(error) == 1419 {}
        return made
    }

    // MARK: Reading back

    @Test("Everything made reads back with every attribute, option, index, key, check, partition, routine and event", arguments: servers)
    func readsBack(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("catalog_read", on: server) { session, database in
            let made = try await Self.makeFixture(session, database: database)
            let reader = MySQLCatalogReader(server: session.server)
            let objects = try await reader.objects(in: "", database: database, session: session)
            #expect(Set(objects.map(\.ref.name)).isSuperset(of: ["parent", "kid", "part", "plain", "v_kid", "v_v", "loop_a", "loop_b"]))
            #expect(objects.first { $0.ref.name == "part" }?.traits.contains(.partitioned) == true)
            #expect(objects.first { $0.ref.name == "v_kid" }?.kind == .view)

            let kid = RelationalObjectRef(database: database, schema: "", name: "kid")
            let details = try await reader.mysqlDetails(of: kid, session: session)
            func column(_ name: String) -> RelationalColumnInfo? { details.details.columns.first { $0.name == name } }
            #expect(column("id")?.identity == .byDefault && column("id")?.type.name == "bigint unsigned" && column("id")?.isPrimaryKey == true)
            #expect(column("name")?.defaultExpression == "'it''s \\\\ x'" && column("name")?.collation == "latin1_swedish_ci" && column("name")?.comment == "name 'q'")
            #expect(column("price")?.defaultExpression == "0.00")
            #expect(column("flags")?.defaultExpression == "b'101'")
            #expect(column("bin")?.defaultExpression == "0x616263")
            #expect(column("made")?.defaultExpression == "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)")
            #expect(column("touched")?.defaultExpression == "NULL ON UPDATE CURRENT_TIMESTAMP")
            #expect(column("r")?.defaultExpression == "(rand() * 2)")
            #expect(column("label")?.defaultExpression == "(concat(_utf8mb4'a',_utf8mb4'\\'b'))")
            #expect(column("doc")?.defaultExpression == "(json_object(_utf8mb4'k',_utf8mb4'v'))")
            #expect(column("status")?.type.enumLabels == ["new", "it's done"] && column("status")?.defaultExpression == "'new'")
            #expect(column("tags")?.defaultExpression == "'a,b'")
            #expect(column("full_name")?.computedExpression?.contains("concat(") == true && column("full_name")?.isPersisted == false)
            #expect(column("total")?.computedExpression == "(`price` * 2)" && column("total")?.isPersisted == true)
            #expect(column("secret")?.isHidden == true && column("secret")?.defaultExpression == "7")
            #expect(column("g")?.type.name == "point SRID 4326")
            #expect(column("parent_id")?.references?.table.name == "parent")
            let indexes = Dictionary(uniqueKeysWithValues: details.details.indexes.map { ($0.name, $0) })
            #expect(details.details.indexes.first?.name == "PRIMARY")
            #expect(indexes["idx_name_prefix"]?.keys == [RelationalIndexKey(column: "`name`(10)", isDescending: true, isExpression: true), RelationalIndexKey(column: "price")])
            #expect(indexes["idx_fn"]?.keys == [RelationalIndexKey(column: "lower(`label`)", isExpression: true)])
            #expect(indexes["ft_name"]?.method == "FULLTEXT" && indexes["sp_g"]?.method == "SPATIAL")
            #expect(details.facts(ofIndex: "idx_invis")?.isVisible == false && indexes["idx_invis"]?.comment == "hidden 'one'")
            let constraints = Dictionary(uniqueKeysWithValues: details.details.constraints.map { ($0.name, $0) })
            #expect(constraints["fk_parent"]?.onDelete == .setNull && constraints["fk_parent"]?.onUpdate == .cascade)
            #expect(constraints["chk_price"]?.definition == "((`price` >= 0) and (`name` <> _utf8mb4'it\\'s'))")
            #expect(constraints["chk_off"]?.isEnabled == false)
            #expect(details.options.comment == "kid table" && details.options.statsPersistent == "1" && details.options.autoIncrement ?? 0 >= 100)
            #expect(details.hasFullTextIndex && details.rowIdentity == ["id"])
            if made.trigger { #expect(details.triggers.map(\.name) == ["trg_kid_bi", "trg_kid_bi2"]) }

            let parent = try await reader.mysqlDetails(of: RelationalObjectRef(database: database, schema: "", name: "parent"), session: session)
            #expect(parent.details.referencedBy.map(\.constraint) == ["fk_parent"])
            #expect(parent.details.constraints.contains { $0.kind == .unique && $0.name == "uq_code" })

            let part = try await reader.mysqlDetails(of: RelationalObjectRef(database: database, schema: "", name: "part"), session: session)
            #expect(part.partitioning?.method == "RANGE" && part.partitioning?.partitions.map(\.name) == ["p2019", "pmax"])
            #expect(part.partitioning?.clause.hasPrefix("PARTITION BY RANGE") == true)

            let view = try await reader.mysqlDetails(of: RelationalObjectRef(database: database, schema: "", name: "v_kid"), session: session)
            #expect(view.view?.algorithm == "UNDEFINED" && view.details.viewDefinition?.contains("from (`kid` `k` join `parent` `p`") == true)
            #expect(view.details.viewDefinition?.contains(database) == false)

            let routines = try await reader.routineInfos(in: database, session: session)
            let procedure = try #require(routines.first { $0.routine.name == "p_kids" })
            #expect(procedure.routine.arguments == "IN pid int, OUT n bigint, INOUT s varchar(20)" && procedure.securityType == "INVOKER")
            if made.function { #expect(routines.first { $0.routine.name == "f_double" }?.returns == "int") }
            let events = try await reader.events(in: database, session: session)
            #expect(events.first?.schedule == .every(value: "1", field: "DAY", starts: "2030-01-01 00:00:00", ends: nil) && events.first?.isEnabled == false)

            // Every definition runs as written in a database of its own.
            let definitions = [try await reader.definition(of: .object(kid, .table), session: session),
                               try await reader.definition(of: .routine(procedure.routine), session: session)]
            #expect(definitions[1].hasPrefix("DELIMITER //\nCREATE DEFINER="))
            let count = try await reader.exactRowCount(of: kid, session: session, timeout: .seconds(30))
            #expect(count == 2)
            let completion = try await reader.completionCatalog(database: database, session: session)
            #expect(completion.columns[kid]?.contains { $0.name == "secret" } == true && completion.routines.contains { $0.name == "p_kids" })
        }
    }

    // MARK: The explorer

    @Test("The explorer walks the fixture, and search finds it where the tree puts it", arguments: servers)
    func explorer(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("catalog_tree", on: server) { session, database in
            let made = try await Self.makeFixture(session, database: database)
            let tree = MySQLExplorerTree(server: session.server, options: MySQLExplorerOptions(showsAllDatabases: true, showsSystemDatabases: false))
            let roots = try await tree.roots(session: session)
            #expect(roots.map(\.kind) == ["databases", "users", "roles"])
            let databases = try await tree.children(of: roots[0], session: session)
            #expect(!databases.contains { $0.title == "mysql" })
            let databaseNode = try #require(databases.first { $0.title == database })
            let folders = try await tree.children(of: databaseNode, session: session)
            #expect(folders.map(\.kind) == ["tables", "views", "storedProcedures", "functions", "events"])
            let tables = try await tree.children(of: folders[0], session: session)
            let kidNode = try #require(tables.first { $0.title == "kid" })
            #expect(kidNode.id == "databases/database:\(MySQLExplorerNodes.escape(database))/tables/table:kid")
            #expect(tables.first { $0.title == "plain" }?.badges.contains(RelationalExplorerBadge("MyISAM")) == true)
            let partNode = try #require(tables.first { $0.title == "part" })
            #expect(try await tree.children(of: partNode, session: session).map(\.kind).last == "partitions")
            let kidFolders = try await tree.children(of: kidNode, session: session)
            #expect(kidFolders.map(\.kind) == ["columns", "indexes", "foreignKeys", "checks", "triggers"])
            let columns = try await tree.children(of: kidFolders[0], session: session)
            #expect(columns.first?.detail == "PK, bigint unsigned, not null, auto_increment")
            #expect(columns.first { $0.title == "secret" }?.badges.contains(RelationalExplorerBadge("Invisible")) == true)
            let indexes = try await tree.children(of: kidFolders[1], session: session)
            #expect(indexes.first?.title == "PRIMARY" && indexes.first { $0.title == "idx_invis" }?.isDimmed == true)
            #expect(try await tree.children(of: kidFolders[2], session: session).map(\.title) == ["fk_parent"])
            #expect(try await tree.children(of: kidFolders[3], session: session).map(\.title) == ["chk_off", "chk_price"])
            #expect(try await tree.children(of: kidFolders[4], session: session).count == (made.trigger ? 2 : 0))
            let procedures = try await tree.children(of: folders[2], session: session)
            let parameters = try await tree.children(of: try #require(procedures.first), session: session)
            #expect(parameters.map(\.detail) == ["IN · int", "OUT · bigint", "INOUT · varchar(20)"])
            let events = try await tree.children(of: folders[4], session: session)
            #expect(events.first?.isDimmed == true && events.first?.detail == "Every 1 day")
            let users = try await tree.children(of: roots[1], session: session)
            #expect(users.contains { $0.title == "admin@%" })
            // The Roles folder holds roles and never a user (the Aurora-like servers have Aurora’s rds_superuser_role).
            let roles = try await tree.children(of: roots[2], session: session)
            #expect(!roles.contains { $0.title == "admin@%" })
            if server.isAuroraLike {
                #expect(roles.contains { $0.title == "rds_superuser_role@%" && $0.target == .other(kind: "role", database: nil, schema: nil,
                                                                                                name: "`rds_superuser_role`@`%`", parent: nil) })
            }

            let found = try await tree.search("kid", session: session, limit: 50)
            let table = try #require(found.first { $0.kind == "table" && $0.title == "kid" && $0.database == database })
            #expect(table.id == kidNode.id)
            let columnMatches = try await tree.search("parent_id", session: session, limit: 500)
            let column = try #require(columnMatches.first { $0.kind == "column" && $0.title == "parent_id" && $0.database == database })
            #expect(MySQLExplorerTree.ancestorIDs(of: column.id).contains(kidNode.id))
        }
    }

    // MARK: Scripts

    @Test("scriptObjects remakes every object with its rows in a fresh database, matching SHOW CREATE and the data exactly", arguments: servers)
    func roundTrip(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("catalog_from", on: server) { session, database in
            _ = try await Self.makeFixture(session, database: database)
            let objects = try await MySQLScripting.scriptableObjects(in: database, session: session)
            let progress = LockedValue<[TransferProgress]>([])
            let script = try await session.dialect.as(MySQLDialect.self).scriptObjects(objects.map(\.target), options: RelationalScriptOptions(data: .schemaAndData),
                                                                                     session: session) { update in progress.withLock { $0.append(update) } }
            #expect(script.contains("SET @puggledb_foreign_key_checks = @@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS = 0;"))
            #expect(!script.contains("DEFINER="))
            #expect(progress.withLock { $0.last?.documents } == progress.withLock { $0.last?.expectedDocuments })
            try await MySQLLive.withScratchDatabase("catalog_to", on: server) { copy, copyDatabase in
                for statement in MySQLCatalogScriptSplitter.statements(script) {
                    do {
                        _ = try await copy.execute(statement, in: copyDatabase)
                    } catch {
                        Issue.record("The script’s statement failed: \(statement.prefix(300))\n\(error.localizedDescription)")
                        throw error
                    }
                }
                for object in objects {
                    let source = try await MySQLCatalogReader(server: session.server).definition(of: object.target, session: session)
                    var target = object.target
                    target = Self.retarget(target, to: copyDatabase)
                    let made = try await MySQLCatalogReader(server: copy.server).definition(of: target, session: copy)
                    #expect(made == source, "\(object.displayName) differs after the round trip")
                }
                for table in ["parent", "kid", "part", "plain", "loop_a", "loop_b"] {
                    let select = "SELECT * FROM `\(table)` ORDER BY 1"
                    let before = try await session.query(Self.hexSelect(table, session: session, database: database), in: database).rows
                    let after = try await copy.query(Self.hexSelect(table, session: copy, database: copyDatabase), in: copyDatabase).rows
                    #expect(before == after, "\(table)’s rows differ after the round trip (\(select))")
                }
            }
        }
    }

    /// A target moved to another database.
    static func retarget(_ target: RelationalDefinitionTarget, to database: String) -> RelationalDefinitionTarget {
        switch target {
        case .object(let ref, let kind): return .object(RelationalObjectRef(database: database, schema: "", name: ref.name), kind)
        case .routine(var routine):
            routine.database = database
            return .routine(routine)
        case .trigger(let ref, let name): return .trigger(RelationalObjectRef(database: database, schema: "", name: ref.name), name)
        case .other(let kind, _, let schema, let name, let parent):
            return .other(kind: kind, database: database, schema: schema, name: name,
                          parent: parent.map { RelationalObjectRef(database: database, schema: "", name: $0.name) })
        default: return target
        }
    }

    /// A SELECT of a table’s stored columns, invisible ones included, binary and spatial ones as hexadecimal, in key order.
    static func hexSelect(_ table: String, session: any RelationalSession, database: String) async throws -> String {
        let columns = try await MySQLCatalogReader(server: nil).columnsWithFacts(of: RelationalObjectRef(database: database, schema: "", name: table),
                                                                                 session: session)
        let list = columns.map { column, _ in
            let name = MySQLCatalogText.quote(column.name)
            switch column.type.category {
            case .binary, .spatial: return "HEX(\(name))"
            case .bitString: return "\(name) + 0"
            default: return name
            }
        }
        return "SELECT " + list.joined(separator: ", ") + " FROM " + MySQLCatalogText.quote(table) + " ORDER BY 1, 2"
    }

    @Test("Script As writes runnable CREATE, DROP and templates, and dependencies follow views and keys", arguments: servers)
    func scriptAs(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("catalog_script", on: server) { session, database in
            let made = try await Self.makeFixture(session, database: database)
            let kid = RelationalObjectRef(database: database, schema: "", name: "kid")
            let dialect = try #require(session.dialect as? MySQLDialect)
            let create = try await dialect.script(.create, for: .object(kid, .table), options: RelationalScriptOptions(checkExistence: true, includeIndexes: false),
                                                  session: session)
            // The default’s backslash reads otherwise in some sql_mode, so the CREATE comes in the neutral one, and the
            // session’s own comes back after.
            let neutral = "SET @puggledb_sql_mode = @@SESSION.sql_mode;\nSET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';\n"
            let restoring = "\n\nSET SESSION sql_mode = @puggledb_sql_mode;\n"
            #expect(create.hasPrefix(neutral + "CREATE TABLE IF NOT EXISTS `kid`") && create.hasSuffix(restoring))
            #expect(!create.contains("KEY `idx_name_prefix`") && create.contains("PRIMARY KEY (`id`)"))
            let view = try await dialect.script(.createOrAlter, for: .object(RelationalObjectRef(database: database, schema: "", name: "v_kid"), .view),
                                                options: RelationalScriptOptions(), session: session)
            #expect(view.hasPrefix(neutral + "CREATE OR REPLACE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v_kid` AS") && view.hasSuffix(restoring))
            let console = try await session.openConnection(to: database)
            for statement in try MySQLScript(view).statements { _ = try await console.execute(statement.text) }
            await console.close()
            let routine = RelationalRoutine(database: database, schema: "", name: "p_kids", routineID: "PROCEDURE", kind: .procedure)
            let call = try await dialect.script(.execute, for: .routine(routine), options: RelationalScriptOptions(), session: session)
            #expect(call == "SET @s = <s, varchar(20),>;\nCALL `p_kids`(<pid, int,>, @n, @s);\nSELECT @n AS `n`, @s AS `s`;\n")
            let insert = try await dialect.script(.insert, for: .object(kid, .table), options: RelationalScriptOptions(), session: session)
            #expect(!insert.contains("`total`") && !insert.contains("`full_name`") && insert.contains("`secret`"))

            let uses = try await dialect.dependencies(of: .object(RelationalObjectRef(database: database, schema: "", name: "v_v"), .view), session: session)
            #expect(uses.uses == [.object(RelationalObjectRef(database: database, schema: "", name: "v_kid"), .view)])
            let parent = try await dialect.dependencies(of: .object(RelationalObjectRef(database: database, schema: "", name: "parent"), .table), session: session)
            #expect(parent.usedBy.contains(.object(kid, .table)) && parent.usedBy.contains(.object(RelationalObjectRef(database: database, schema: "", name: "v_kid"), .view)))
            #expect(parent.note != nil)
            if made.function {
                let routine = RelationalRoutine(database: database, schema: "", name: "f_double", routineID: "FUNCTION", kind: .function)
                let usedBy = try await dialect.dependencies(of: .routine(routine), session: session).usedBy
                #expect(usedBy == [.object(RelationalObjectRef(database: database, schema: "", name: "v_fn"), .view)])
            }
            let account = try await MySQLCatalogReader(server: session.server).definition(
                of: .other(kind: "user", database: nil, schema: nil, name: "`admin`@`%`", parent: nil), session: session)
            #expect(account.hasPrefix("CREATE USER `admin`@`%` IDENTIFIED WITH ") && account.contains("BY '<password, text,>'"))
        }
    }

    // MARK: ALTER algorithms

    /// One table change: the table it starts from, the edits, and the algorithm the planner must pick.
    struct Change: Sendable {
        var name: String
        var create: String
        var edits: [RelationalTableEdit]
        var algorithm: MySQLAlterAlgorithm
        var lock: MySQLAlterLock?
        /// Checks the table afterwards.
        var check: (@Sendable (MySQLTableDetails) -> Bool)?
    }

    static let base = "CREATE TABLE t (id INT NOT NULL PRIMARY KEY, a INT, b VARCHAR(10) COLLATE utf8mb4_0900_ai_ci, c VARCHAR(10) COLLATE utf8mb4_0900_ai_ci COMMENT 'c', d INT NOT NULL DEFAULT 1, e ENUM('x','y'), ts TIMESTAMP(3) NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) INVISIBLE, KEY idx_a (a)) ENGINE=InnoDB"

    static func draft(_ name: String, _ type: String, nullable: Bool = true, defaultValue: String? = nil, collation: String? = nil, comment: String? = nil)
        -> RelationalColumnDraft {
        RelationalColumnDraft(name: name, type: type, isNullable: nullable, defaultExpression: defaultValue, collation: collation, comment: comment)
    }

    static let changes: [Change] = [
        Change(name: "add a column last", create: base, edits: [.addColumn(draft("x", "int"))], algorithm: .instant),
        Change(name: "add a column first", create: base, edits: [.addColumn(draft("x", "int")), .moveColumn(name: "x", to: 0)], algorithm: .instant,
               check: { $0.details.columns.first?.name == "x" }),
        Change(name: "drop a column", create: base, edits: [.dropColumn(name: "d")], algorithm: .instant),
        Change(name: "drop an indexed column", create: base, edits: [.dropColumn(name: "a")], algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "rename a column", create: base, edits: [.renameColumn(name: "a", to: "a2")], algorithm: .instant),
        Change(name: "change a comment, keeping INVISIBLE and ON UPDATE", create: base,
               edits: [.setComment(column: "ts", text: "touched")], algorithm: .instant,
               check: { details in
                   let column = details.details.columns.first { $0.name == "ts" }
                   return column?.comment == "touched" && column?.isHidden == true
                       && column?.defaultExpression == "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)"
               }),
        Change(name: "change a default", create: base, edits: [.alterColumn(name: "d", draft: draft("d", "int", nullable: false, defaultValue: "5"))],
               algorithm: .instant, check: { $0.details.columns.first { $0.name == "d" }?.defaultExpression == "5" }),
        Change(name: "add an ENUM label at the end", create: base, edits: [.alterColumn(name: "e", draft: draft("e", "enum('x','y','z')", collation: "utf8mb4_0900_ai_ci"))],
               algorithm: .instant),
        Change(name: "lengthen a VARCHAR within its length byte", create: base,
               edits: [.alterColumn(name: "b", draft: draft("b", "varchar(20)", collation: "utf8mb4_0900_ai_ci"))], algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "lengthen a VARCHAR past its length byte", create: base,
               edits: [.alterColumn(name: "b", draft: draft("b", "varchar(100)", collation: "utf8mb4_0900_ai_ci"))], algorithm: .copy),
        Change(name: "change a type", create: base, edits: [.alterColumn(name: "d", draft: draft("d", "bigint", nullable: false, defaultValue: "1"))],
               algorithm: .copy),
        Change(name: "make a column NOT NULL", create: base, edits: [.alterColumn(name: "a", draft: draft("a", "int", nullable: false))],
               algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "move a column", create: base, edits: [.moveColumn(name: "c", to: 1)], algorithm: .inplace, lock: MySQLAlterLock.none,
               check: { $0.details.columns.map(\.name).prefix(2) == ["id", "c"] }),
        Change(name: "add an index", create: base, edits: [.addIndex(RelationalIndexDraft(name: "idx_b", keys: [RelationalIndexKey(column: "b")]))],
               algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "add a FULLTEXT index", create: base,
               edits: [.addIndex(RelationalIndexDraft(name: "ft_c", keys: [RelationalIndexKey(column: "c")], method: "FULLTEXT"))], algorithm: .inplace, lock: .shared),
        Change(name: "add an index on an expression", create: base,
               edits: [.addIndex(RelationalIndexDraft(name: "idx_fn", keys: [RelationalIndexKey(column: "abs(`a`)", isExpression: true)]))],
               algorithm: .inplace, lock: .shared),
        Change(name: "add a CHECK", create: base, edits: [.addConstraint(RelationalConstraintDraft(name: "chk_d", kind: .check, expression: "d > 0"))],
               algorithm: .copy),
        Change(name: "add a foreign key", create: base + ";CREATE TABLE r (id INT NOT NULL PRIMARY KEY)",
               edits: [.addConstraint(RelationalConstraintDraft(name: "fk_r", kind: .foreignKey, columns: ["a"],
                                                                foreignKey: RelationalForeignKeyTarget(table: RelationalObjectRef(database: "", schema: "", name: "r"), columns: ["id"])))],
               algorithm: .copy),
        Change(name: "add a foreign key without checking rows", create: base + ";CREATE TABLE r (id INT NOT NULL PRIMARY KEY)",
               edits: [.addConstraint(RelationalConstraintDraft(name: "fk_r", kind: .foreignKey, columns: ["a"],
                                                                foreignKey: RelationalForeignKeyTarget(table: RelationalObjectRef(database: "", schema: "", name: "r"), columns: ["id"]),
                                                                checksExistingRows: false))],
               algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "drop the primary key", create: base, edits: [.dropConstraint(name: "PRIMARY")], algorithm: .copy),
        Change(name: "replace the primary key", create: base,
               edits: [.dropConstraint(name: "PRIMARY"), .addConstraint(RelationalConstraintDraft(kind: .primaryKey, columns: ["id", "d"]))],
               algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "change the table’s comment", create: base, edits: [.setComment(column: nil, text: "new")], algorithm: .inplace, lock: MySQLAlterLock.none),
        Change(name: "add a column to a table with a FULLTEXT index", create: "CREATE TABLE t (id INT NOT NULL PRIMARY KEY, body TEXT, FULLTEXT KEY ft (body))",
               edits: [.addColumn(draft("x", "int"))], algorithm: .copy),
        Change(name: "add an AUTO_INCREMENT column", create: "CREATE TABLE t (code INT NOT NULL PRIMARY KEY)",
               edits: [.addColumn(RelationalColumnDraft(name: "n", type: "int", isNullable: false, identity: .init()))], algorithm: .inplace, lock: .shared),
        Change(name: "add a stored generated column", create: base,
               edits: [.addColumn(RelationalColumnDraft(name: "g", type: "int", computedExpression: "id * 2", isPersisted: true))], algorithm: .copy),
        Change(name: "add a virtual generated column", create: base,
               edits: [.addColumn(RelationalColumnDraft(name: "g", type: "int", computedExpression: "id * 2"))], algorithm: .instant),
        Change(name: "add, rename and comment at once", create: base,
               edits: [.addColumn(draft("x", "int")), .renameColumn(name: "a", to: "a2"), .setComment(column: "b", text: "bee")], algorithm: .instant),
        Change(name: "add a column and move another after it", create: base,
               edits: [.addColumn(draft("x", "int")), .moveColumn(name: "x", to: 1), .moveColumn(name: "c", to: 2)], algorithm: .instant,
               check: { $0.details.columns.map(\.name).prefix(3) == ["id", "x", "c"] }),
        Change(name: "drop a column and move another", create: base, edits: [.dropColumn(name: "d"), .moveColumn(name: "e", to: 1)], algorithm: .instant,
               check: { $0.details.columns.map(\.name).prefix(2) == ["id", "e"] }),
        Change(name: "add a column to a MyISAM table", create: "CREATE TABLE t (id INT NOT NULL PRIMARY KEY, a INT) ENGINE=MyISAM",
               edits: [.addColumn(draft("x", "int"))], algorithm: .copy),
        Change(name: "rename a MyISAM column", create: "CREATE TABLE t (id INT NOT NULL PRIMARY KEY, a INT) ENGINE=MyISAM",
               edits: [.renameColumn(name: "a", to: "a2")], algorithm: .instant),
    ]

    @Test("Each change runs with the algorithm the planner picks, and MySQL refuses the next faster one", arguments: servers)
    func algorithms(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("catalog_alter", on: server) { session, database in
            // One connection of its own runs every change, so a plan’s SET FOREIGN_KEY_CHECKS pair stays together.
            let connection = try await session.openConnection(database: database)
            for change in Self.changes {
                for statement in ["DROP TABLE IF EXISTS t", "DROP TABLE IF EXISTS r"] + change.create.components(separatedBy: ";") {
                    _ = try await connection.execute(statement)
                }
                let table = RelationalObjectRef(database: database, schema: "", name: "t")
                let edits = change.edits.map { Self.retargetForeignKeys($0, database: database) }
                let plan = try await MySQLScripting.changePlan(edits, for: table, session: session)
                #expect(plan.algorithm == change.algorithm, "\(change.name): the plan picked \(plan.algorithm?.rawValue ?? "nothing")\n\(plan.statements)")
                #expect(plan.lock == change.lock, "\(change.name): the plan’s lock")
                #expect(!plan.relationalPlan.runsInTransaction && plan.relationalPlan.requiresRebuild == (change.algorithm == .copy))
                if let faster = Self.faster(plan) {
                    do {
                        for statement in faster { _ = try await connection.execute(statement) }
                        Issue.record("\(change.name): MySQL took a faster algorithm than the plan’s:\n\(faster)")
                    } catch let error where [1845, 1846].contains(MySQLCatalogErrors.number(error) ?? 0) {
                        // A refused plan with a SET pair leaves FOREIGN_KEY_CHECKS off; put it back.
                        _ = try await connection.execute("SET FOREIGN_KEY_CHECKS = 1")
                    }
                }
                do {
                    for statement in plan.statements { _ = try await connection.execute(statement) }
                } catch {
                    Issue.record("\(change.name): the plan failed: \(error.localizedDescription)\n\(plan.statements)")
                }
                if let check = change.check {
                    let details = try await MySQLCatalogReader(server: session.server).mysqlDetails(of: table, session: session)
                    #expect(check(details), "\(change.name): the table isn’t as the edits asked")
                }
            }
            await connection.close()
        }
    }

    /// A foreign key draft pointing at the scratch database’s table.
    static func retargetForeignKeys(_ edit: RelationalTableEdit, database: String) -> RelationalTableEdit {
        guard case .addConstraint(var draft) = edit, var target = draft.foreignKey else { return edit }
        target.table.database = database
        draft.foreignKey = target
        return .addConstraint(draft)
    }

    /// The plan’s statements with the next faster algorithm (or lock); nil for an instant plan.
    static func faster(_ plan: MySQLChangePlan) -> [String]? {
        let (from, to): (String, String)
        switch (plan.algorithm, plan.lock) {
        case (.copy?, _): (from, to) = ("ALGORITHM=COPY", "ALGORITHM=INPLACE, LOCK=SHARED")
        case (.inplace?, .shared?): (from, to) = ("LOCK=SHARED", "LOCK=NONE")
        case (.inplace?, _): (from, to) = ("ALGORITHM=INPLACE, LOCK=NONE", "ALGORITHM=INSTANT")
        default: return nil
        }
        return plan.statements.map { $0.replacingOccurrences(of: from, with: to) }
    }

    // MARK: DDL writers

    @Test("The DDL writers’ statements run: a whole table from a draft, indexes, constraints, renames, comments, truncation and drops", arguments: servers)
    func writers(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("catalog_ddl", on: server) { session, database in
            let dialect = MySQLDialect(server: session.server)
            func run(_ statements: [String]) async throws {
                for statement in statements { _ = try await session.execute(statement, in: database) }
            }
            let parentRef = RelationalObjectRef(database: database, schema: "", name: "parent")
            try await run(dialect.createTable(parentRef, columns: [RelationalColumnDraft(name: "id", type: "int", isNullable: false, identity: .init()),
                                                                   RelationalColumnDraft(name: "code", type: "varchar(10)", comment: "it's")],
                                              comment: "Parents"))
            let draft = MySQLTableDraft(
                table: RelationalObjectRef(database: database, schema: "", name: "kid"),
                columns: [RelationalColumnDraft(name: "id", type: "bigint unsigned", isNullable: false, identity: .init()),
                          RelationalColumnDraft(name: "parent_id", type: "int"),
                          RelationalColumnDraft(name: "name", type: "varchar(40)", defaultExpression: "'it''s'", collation: "utf8mb4_bin", comment: "Name"),
                          RelationalColumnDraft(name: "made", type: "datetime(3)", isNullable: false, defaultExpression: "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)"),
                          RelationalColumnDraft(name: "touched", type: "timestamp", defaultExpression: "NULL ON UPDATE CURRENT_TIMESTAMP"),
                          RelationalColumnDraft(name: "token", type: "char(36)", defaultExpression: "uuid()"),
                          RelationalColumnDraft(name: "g", type: "point SRID 4326", isNullable: false),
                          RelationalColumnDraft(name: "twice", type: "bigint", computedExpression: "secret * 2", isPersisted: true),
                          RelationalColumnDraft(name: "secret", type: "int", defaultExpression: "7")],
                invisibleColumns: ["secret"], primaryKey: ["id"],
                indexes: [RelationalIndexDraft(name: "idx_name", keys: [RelationalIndexKey(column: "`name`(10)", isDescending: true, isExpression: true)]),
                          RelationalIndexDraft(name: "sp_g", keys: [RelationalIndexKey(column: "g")], method: "SPATIAL"),
                          RelationalIndexDraft(name: "idx_fn", keys: [RelationalIndexKey(column: "lower(`name`)", isExpression: true)], options: ["INVISIBLE": ""])],
                constraints: [RelationalConstraintDraft(name: "fk_parent", kind: .foreignKey, columns: ["parent_id"],
                                                        foreignKey: RelationalForeignKeyTarget(table: parentRef, columns: ["id"]), onDelete: .cascade),
                              RelationalConstraintDraft(name: "chk_name", kind: .check, expression: "name <> ''")],
                options: MySQLTableOptions(engine: "InnoDB", characterSet: "utf8mb4", collation: "utf8mb4_0900_ai_ci", comment: "Kids", autoIncrement: 50,
                                           statsPersistent: "1"))
            #expect(draft.problem == nil)
            try await run(dialect.createTable(draft))
            let kid = try await MySQLCatalogReader(server: session.server).mysqlDetails(of: draft.table, session: session)
            #expect(kid.facts(of: "secret")?.isInvisible == true && kid.facts(of: "g")?.srid == 4326)
            #expect(kid.details.columns.first { $0.name == "made" }?.defaultExpression == "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)")
            #expect(kid.details.columns.first { $0.name == "token" }?.defaultExpression == "(uuid())")
            #expect(kid.options.autoIncrement == 50 && kid.options.comment == "Kids")
            #expect(kid.facts(ofIndex: "idx_fn")?.isVisible == false && kid.details.constraints.contains { $0.name == "chk_name" })
            try await run(dialect.addColumn(RelationalColumnDraft(name: "extra", type: "int", defaultExpression: "abs(-3)"), to: draft.table))
            try await run(dialect.createIndex(RelationalIndexDraft(name: "idx_extra", keys: [RelationalIndexKey(column: "extra")], isOnline: true), on: draft.table))
            try await run(dialect.addConstraint(RelationalConstraintDraft(name: "uq_extra", kind: .unique, columns: ["extra"]), to: draft.table))
            try await run(dialect.addConstraint(RelationalConstraintDraft(kind: .default, columns: ["extra"], expression: "4"), to: draft.table))
            try await run(dialect.setComment("New comment", on: .object(draft.table, .table)))
            try await run(dialect.rename(draft.table, kind: .table, to: "kids"))
            let kids = RelationalObjectRef(database: database, schema: "", name: "kids")
            try await run(dialect.drop(.index(kids, "idx_extra"), cascade: false))
            try await run(dialect.drop(.other(kind: "checkConstraint", database: database, schema: nil, name: "chk_name", parent: kids), cascade: false))
            try await run(dialect.drop(.other(kind: "foreignKey", database: database, schema: nil, name: "fk_parent", parent: kids), cascade: false))
            try await run(dialect.truncate([kids], options: []))
            let refused = dialect.createIndex(RelationalIndexDraft(name: "idx_where", keys: [RelationalIndexKey(column: "extra")], predicate: "extra > 0"), on: kids)
            do {
                try await run(refused)
                Issue.record("An index with a WHERE was made.")
            } catch let error where MySQLCatalogErrors.number(error) == 1644 {
                #expect(error.localizedDescription.contains("MySQL indexes can’t have a WHERE condition"))
            }
            // Views, routines, triggers and events from drafts, each made for the current user.
            let viewRef = RelationalObjectRef(database: database, schema: "", name: "v_kids")
            try await run(dialect.createView(MySQLViewDraft(view: viewRef, algorithm: "MERGE", query: "SELECT id, name FROM kids", checkOption: "CASCADED")))
            let view = try await MySQLCatalogReader(server: session.server).mysqlDetails(of: viewRef, session: session)
            #expect(view.view?.algorithm == "MERGE" && view.view?.checkOption == "CASCADED")
            try await run(dialect.createView(MySQLViewDraft(view)))
            try await run(dialect.createRoutine(MySQLRoutineDraft(database: database, name: "p_count",
                                                                  parameters: [MySQLRoutineParameter(position: 1, mode: "OUT", name: "n", type: "bigint")],
                                                                  dataAccess: "READS SQL DATA", body: "BEGIN SELECT COUNT(*) INTO n FROM kids; END")))
            try await run(dialect.createEvent(MySQLEventDraft(database: database, name: "e_purge", schedule: .at("2031-01-01 00:00:00"), isEnabled: false,
                                                              comment: "later", body: "DELETE FROM kids")))
            try await run([MySQLEventDraft.enable(false, database: database, name: "e_purge")])
            do {
                try await run(dialect.createTrigger(MySQLTriggerDraft(table: kids, name: "trg_kids", body: "BEGIN SET NEW.name = trim(NEW.name); END")))
            } catch let error where MySQLCatalogErrors.number(error) == 1419 {}
            do {
                try await run(dialect.createRoutine(MySQLRoutineDraft(database: database, name: "f_twice", kind: .function,
                                                                      parameters: [MySQLRoutineParameter(position: 1, name: "x", type: "int")],
                                                                      isDeterministic: true, dataAccess: "NO SQL", body: "RETURN x * 2")))
            } catch let error where MySQLCatalogErrors.number(error) == 1419 {}
            let routines = try await MySQLCatalogReader(server: session.server).routineInfos(in: database, session: session)
            #expect(routines.first { $0.routine.name == "p_count" }?.dataAccess == "READS SQL DATA")
            let events = try await MySQLCatalogReader(server: session.server).events(in: database, session: session)
            #expect(events.first?.schedule == .at("2031-01-01 00:00:00") && events.first?.comment == "later")
            try await run(dialect.drop(.object(viewRef, .view), cascade: false))
            try await run(dialect.drop(.object(kids, .table), cascade: true))
            try await run(dialect.drop(.object(parentRef, .table), cascade: false))
        }
    }
}

extension RelationalDialect {
    /// The dialect as a concrete type, for tests that call a kind’s own members.
    func `as`<T: RelationalDialect>(_ type: T.Type) -> T {
        self as! T
    }
}
