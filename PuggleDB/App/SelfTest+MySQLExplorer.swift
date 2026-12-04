#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's self-test checks in a MySQL window: the explorer's tree of a real server's databases, tables,
/// views, routines, triggers and events, its context menus, search, Select Top Rows, its renames and drops as MySQL
/// makes them, and the Details pane's MySQL properties and sections. Check names start "mysql explorer: ". Make only objects named `puggledb_t_…` (in a scratch database of
/// that name), and remove them; leave the window as it was found (tabs closed, the explorer's selection back on the
/// connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the shared commands
    /// MySQL hides stay out of the explorer's menus, which changes run in a transaction, and what the Details pane says
    /// about each kind of node.
    static func checkMySQLExplorerOffline(app: AppModel, controller: MySQLWindowController) async {
        let menu = RelationalExplorerMenu(window: controller)
        menu.command("New Schema…", #selector(RelationalWindowController.newSchema(_:)), in: .create)
        menu.command("New Console", #selector(RelationalWindowController.newConsole(_:)), in: .create)
        check("mysql explorer: shared commands MySQL has no use for (New Schema…) stay out of the explorer's menus",
              menu.items.map(\.title) == ["New Console"] && !controller.canPerform(#selector(RelationalWindowController.newSchema(_:))),
              menu.items.map(\.title).joined(separator: ", "))
        check("mysql explorer: only changes to rows run together in a transaction (MySQL commits structure changes as they run)",
              MySQLChangeRunning.changesRowsOnly("UPDATE t SET a = 1") && MySQLChangeRunning.changesRowsOnly(" insert into t values (1)")
                  && !MySQLChangeRunning.changesRowsOnly("ALTER TABLE t ADD c INT") && !MySQLChangeRunning.changesRowsOnly("TRUNCATE TABLE t"))
        let dialect = MySQLDialect(server: nil)
        check("mysql explorer: statements about the whole server run with no default database, and rows keep their AUTO_INCREMENT values",
              dialect.explorerServerDatabase.isEmpty && dialect.explorerIdentityInsert(for: RelationalObjectRef(database: "d", schema: "", name: "t")).enable.isEmpty)
        // A mark after a backtick joins it to Swift, and not to the server: names are quoted one scalar at a time.
        let mark = "\u{301}", session = MadeUpMySQLSession(profile: MySQLProfile(), state: MadeUpMySQLState())
        let table = RelationalObjectRef(database: "d`" + mark, schema: "", name: "t`" + mark), old = "a`" + mark, new = "b`" + mark
        let quoted = "`d``" + mark + "`.`t``" + mark + "`", renamed = "`a``" + mark + "` TO `b``" + mark + "`"
        let renames: [(RelationalDefinitionTarget, String)] = [
            (.index(table, old), "ALTER TABLE " + quoted + " RENAME INDEX " + renamed),
            (.other(kind: "column", database: table.database, schema: nil, name: old, parent: table), "ALTER TABLE " + quoted + " RENAME COLUMN " + renamed),
            (.other(kind: "event", database: table.database, schema: nil, name: old, parent: nil),
             "ALTER EVENT `d``" + mark + "`.`a``" + mark + "` RENAME TO `d``" + mark + "`.`b``" + mark + "`"),
        ]
        var written: [String] = []
        for (target, _) in renames { written += (try? await dialect.explorerRenamePlan(target, to: new, session: session).statements) ?? [] }
        check("mysql explorer: renames keep names in their backticks, whatever mark follows one inside",
              written.map { Array($0.unicodeScalars) } == renames.map { Array($0.1.unicodeScalars) }, written.joined(separator: "; "))
        var refusals: [String] = []
        for (target, _) in renames {
            do { written += try await dialect.explorerRenamePlan(target, to: "🙂", session: session).statements } catch { refusals.append(error.localizedDescription) }
        }
        check("mysql explorer: a rename to a name with an emoji, which MySQL would write with a question mark, is refused before it's sent",
              refusals.count == renames.count && refusals.allSatisfy { $0.contains("emoji") }, refusals.joined(separator: "; "))
        checkMySQLDetailsOffline(controller: controller)
    }

    // MARK: The Details pane, offline

    /// A made-up table with everything MySQL's columns, keys, triggers and partitions can have.
    private static let detailsTable: MySQLTableDetails = {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "kid")
        func column(_ name: String, _ position: Int, _ type: String, nullable: Bool = false, default value: String? = nil, expression: String? = nil,
                    stored: Bool = false, collation: String? = nil, comment: String? = nil, isPrimaryKey: Bool = false,
                    references: RelationalForeignKeyTarget? = nil) -> RelationalColumnInfo {
            RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type), isNullable: nullable, defaultExpression: value,
                                 computedExpression: expression, isPersisted: stored, collation: collation, comment: comment, isPrimaryKey: isPrimaryKey,
                                 references: references)
        }
        let parent = RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "", name: "parent"), columns: ["id"])
        let columns = [
            column("id", 1, "bigint unsigned", isPrimaryKey: true),
            column("parent_id", 2, "int", nullable: true, references: parent),
            column("name", 3, "varchar(40)", nullable: true, default: "'it''s'", collation: "latin1_swedish_ci", comment: "What it’s called"),
            column("made", 4, "datetime(3)", default: "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)"),
            column("total", 5, "decimal(12,2)", nullable: true, expression: "(`price` * 2)", stored: true),
            column("secret", 6, "int", nullable: true, default: "7"),
            column("code", 7, "char(2)"),
        ]
        let facts = [
            MySQLColumnFacts(name: "id", dataType: "bigint", columnType: "bigint unsigned", isUnsigned: true, isAutoIncrement: true, key: "PRI"),
            MySQLColumnFacts(name: "parent_id", dataType: "int", columnType: "int", key: "MUL"),
            MySQLColumnFacts(name: "name", dataType: "varchar", columnType: "varchar(40)", characterSet: "latin1"),
            MySQLColumnFacts(name: "made", dataType: "datetime", columnType: "datetime(3)", hasExpressionDefault: true, onUpdate: "CURRENT_TIMESTAMP(3)"),
            MySQLColumnFacts(name: "total", dataType: "decimal", columnType: "decimal(12,2)", generation: .stored),
            MySQLColumnFacts(name: "secret", dataType: "int", columnType: "int", isInvisible: true),
            MySQLColumnFacts(name: "code", dataType: "char", columnType: "char(2)", characterSet: "utf8mb4"),
        ]
        let indexFacts = [
            MySQLIndexFacts(name: "PRIMARY", isUnique: true, parts: [.init(column: "id", cardinality: 12)]),
            MySQLIndexFacts(name: "by_name", isVisible: false, parts: [.init(column: "name", prefixLength: 10, isDescending: true), .init(expression: "lower(`code`)")],
                            comment: "for the shop"),
            MySQLIndexFacts(name: "words", type: "FULLTEXT", parts: [.init(column: "name")]),
        ]
        let indexes = [RelationalIndex(name: "PRIMARY", keys: [.init(column: "id")], method: "BTREE", isUnique: true, isPrimary: true, size: 16_384, scans: 7),
                       RelationalIndex(name: "by_name", keys: [.init(column: "name")], method: "BTREE"),
                       RelationalIndex(name: "words", keys: [.init(column: "name")], method: "FULLTEXT")]
        let constraints = [
            RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"], index: "PRIMARY"),
            RelationalConstraint(name: "kid_parent", kind: .foreignKey, columns: ["parent_id"], foreignKey: parent, onUpdate: .noAction, onDelete: .setNull),
            RelationalConstraint(name: "kid_price", kind: .check, columns: [], definition: "(`price` >= 0)"),
            RelationalConstraint(name: "kid_off", kind: .check, columns: [], definition: "(`price` < 9)", isEnabled: false, isTrusted: false),
        ]
        let triggers = [1, 2].map { order in
            MySQLTriggerInfo(database: "shop", name: "kid_\(order)", table: "kid", timing: "BEFORE", event: "UPDATE", order: order, body: "SET NEW.name = TRIM(NEW.name)",
                             definer: "admin@%", sqlMode: "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES", created: "2026-12-01 10:00:00.00")
        }
        let partitioning = MySQLPartitioning(method: "RANGE", expression: "`yr`", partitions: [
            MySQLPartition(name: "p2019", position: 1, description: "2020", estimatedRows: 4, dataLength: 16_384, indexLength: 0, comment: "old"),
            MySQLPartition(name: "pmax", position: 2, description: "MAXVALUE", estimatedRows: 8, dataLength: 16_384, indexLength: 0),
        ])
        let referencing = RelationalConstraintReference(table: RelationalObjectRef(database: "archive", schema: "", name: "old_kid"), constraint: "old_kid_fk",
                                                        columns: ["kid_id"], referencedColumns: ["id"])
        return MySQLTableDetails(
            details: RelationalTableDetails(object: RelationalObject(ref: ref, kind: .table, traits: .partitioned, estimatedRows: 12), columns: columns,
                                            constraints: constraints, indexes: indexes, referencedBy: [referencing], tableSize: 32_768, indexesSize: 16_384,
                                            properties: ["Options": "row_format=DYNAMIC stats_persistent=1"]),
            options: MySQLTableOptions(engine: "InnoDB", rowFormat: "DYNAMIC", characterSet: "utf8mb4", collation: "utf8mb4_0900_ai_ci", comment: "Kids",
                                       autoIncrement: 41),
            columnFacts: facts, indexFacts: indexFacts, partitioning: partitioning, triggers: triggers, estimatedRows: 12, averageRowLength: 2_730,
            dataLength: 32_768, indexLength: 16_384, dataFree: 0, createTime: "2026-12-01 10:00:00", rowVersions: 2)
    }()

    /// A made-up node of the explorer's tree, in `shop` (and its table `kid`, with `inTable`).
    private static func detailsNode(_ kind: MySQLExplorerKind, _ title: String, inTable: Bool = true, values: [String: String] = [:]) -> RelationalExplorerNode {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "kid")
        let target: RelationalDefinitionTarget? = switch kind {
        case .table: .object(ref, .table)
        case .index: .index(ref, title)
        case .trigger: .trigger(ref, title)
        case .column, .foreignKey, .checkConstraint, .partition: .other(kind: kind.rawValue, database: "shop", schema: nil, name: title, parent: ref)
        case .event, .database: .other(kind: kind.rawValue, database: "shop", schema: nil, name: title, parent: nil)
        default: nil
        }
        return RelationalExplorerNode(id: "databases/database:shop/\(kind.rawValue):\(title)", kind: kind.rawValue, title: title, symbol: "circle", database: "shop",
                                      object: inTable ? ref : nil, target: target, values: values)
    }

    /// The Details pane's rows, lists, SQL and comments for each kind of node, from made-up facts.
    private static func checkMySQLDetailsOffline(controller: MySQLWindowController) {
        let subject = MySQLExplorerDetailsModel.Subject.table(detailsTable)
        func rows(_ kind: MySQLExplorerKind, _ title: String, values: [String: String] = [:]) -> [String: String] {
            Dictionary((MySQLExplorerFacts.properties(of: detailsNode(kind, title, values: values), subject: subject) ?? []), uniquingKeysWith: { first, _ in first })
        }
        func text(_ rows: [String: String]) -> String { rows.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " | ") }
        let table = rows(.table, "kid")
        check("mysql explorer: a table's Details are MySQL's, in order: engine, rows, sizes, character set, next AUTO_INCREMENT, partitions, create options",
              table["Kind"] == "Table, partitioned" && table["Engine"] == "InnoDB" && table["Rows"] == "About 12" && table["Character set"] == "utf8mb4"
                  && table["Collation"] == "utf8mb4_0900_ai_ci" && table["Auto-increment"] == "The next row gets 41" && table["Primary key"] == "id"
                  && table["Partitioned by"] == "RANGE (`yr`) · 2 partitions" && table["Referenced by"] == "archive.old_kid"
                  && table["Create options"] == "row_format=DYNAMIC stats_persistent=1" && table["Instant changes"] == "2 of 64" && table["Free space"] == nil
                  && MySQLExplorerFacts.properties(of: detailsNode(.table, "kid"), subject: subject)?.prefix(3).map(\.0) == ["Kind", "Engine", "Rows"], text(table))
        let id = rows(.column, "id")
        let named = rows(.column, "name")
        let made = rows(.column, "made")
        let total = rows(.column, "total")
        let secret = rows(.column, "secret")
        let code = rows(.column, "code")
        check("mysql explorer: a column's Details say its AUTO_INCREMENT, default, ON UPDATE, generated expression, character set, visibility, indexes and where it points",
              id["Auto-increment"] == "The next row gets 41" && id["Default"] == nil && id["Indexes"] == "PRIMARY" && id["Primary key"] == "Part of it"
                  && named["Default"] == "'it''s'" && named["Character set"] == "latin1" && named["Collation"] == "latin1_swedish_ci"
                  && named["Indexes"] == "by_name, words" && made["Default"] == "CURRENT_TIMESTAMP(3)" && made["On update"] == "CURRENT_TIMESTAMP(3)"
                  && total["Generated"] == "Stored with the row" && total["Expression"] == "(`price` * 2)" && secret["Visibility"]?.hasPrefix("Invisible") == true
                  && code["Default"]?.hasPrefix("None") == true && rows(.column, "parent_id")["References"] == "parent (id)"
                  && rows(.column, "parent_id")["Default"] == "NULL",
              [id, named, made, total, secret, code].map(text).joined(separator: " // "))
        let primary = rows(.index, "PRIMARY")
        let byName = rows(.index, "by_name")
        check("mysql explorer: an index's Details say its kind, each part with its prefix, expression, order and distinct values, whether the optimizer sees it, its size and reads",
              primary["Kind"] == "Primary key" && primary["Part"] == "id · ~12 distinct" && primary["Reads"] == "7 since the server’s statistics were reset" && primary["Size"] != nil
                  && byName["Part 1"] == "name(10) DESC" && byName["Part 2"] == "(lower(`code`))" && byName["Visible"]?.hasPrefix("No") == true
                  && byName["Comment"] == "for the shop" && byName["Size"] == nil && rows(.index, "words")["Kind"] == "Full-text", text(primary) + " // " + text(byName))
        let key = rows(.foreignKey, "kid_parent")
        let off = rows(.checkConstraint, "kid_off")
        let trigger = rows(.trigger, "kid_2")
        let partition = rows(.partition, "p2019", values: ["name": "p2019", "position": "1"])
        check("mysql explorer: foreign keys, checks, triggers and partitions say what they do",
              key["References"] == "parent (id)" && key["On delete"] == "SET NULL" && key["On update"] == "NO ACTION" && off["Expression"] == "(`price` < 9)"
                  && off["Enforced"]?.hasPrefix("No") == true && trigger["Fires"] == "BEFORE UPDATE, for each row" && trigger["Order"] == "2 of 2"
                  && trigger["Definer"] == "admin@%" && partition["Holds"] == "Less than 2020"
                  && partition["Position"] == "1 of 2" && partition["Comment"] == "old", [key, off, trigger, partition].map(text).joined(separator: " // "))
        let lists = MySQLExplorerFacts.lists(of: detailsNode(.table, "kid"), subject: subject)
        func item(_ list: String, _ title: String) -> MySQLExplorerList.Item? { lists.first { $0.title == list }?.items.first { $0.title == title } }
        check("mysql explorer: a table's lists hold its columns, indexes, foreign keys, checks, triggers and partitions, each with a line about it",
              lists.map(\.title) == ["Columns", "Indexes", "Foreign Keys", "Checks", "Triggers", "Partitions"]
                  && item("Columns", "id")?.detail == "bigint unsigned · primary key · AUTO_INCREMENT"
                  && item("Columns", "name")?.detail == "varchar(40) · default 'it''s' · latin1" && item("Columns", "name")?.note == "What it’s called"
                  && item("Columns", "total")?.detail == "decimal(12,2) · stored: (`price` * 2)" && item("Columns", "secret")?.detail.hasSuffix("invisible") == true
                  && item("Indexes", "by_name")?.detail == "Index · name(10) DESC, (lower(`code`)) · invisible" && item("Indexes", "PRIMARY")?.detail.hasSuffix("7 reads") == true
                  && item("Foreign Keys", "kid_parent")?.detail == "(parent_id) → parent (id) · on delete set null" && item("Checks", "kid_off")?.isDimmed == true
                  && item("Partitions", "pmax")?.detail.hasPrefix("Less than MAXVALUE · about 8 rows") == true,
              lists.map { "\($0.title): " + $0.items.map { "\($0.title) (\($0.detail))" }.joined(separator: ", ") }.joined(separator: " // "))

        let viewInfo = MySQLViewInfo(algorithm: "MERGE", definer: "admin@%", securityType: "INVOKER", checkOption: "CASCADED", isUpdatable: false, query: "select 1 AS `one`")
        let viewSubject = MySQLExplorerDetailsModel.Subject.table(MySQLTableDetails(
            details: RelationalTableDetails(object: RelationalObject(ref: detailsTable.details.object.ref, kind: .view), columns: []), view: viewInfo))
        let view = Dictionary(MySQLExplorerFacts.properties(of: detailsNode(.view, "v"), subject: viewSubject) ?? [], uniquingKeysWith: { first, _ in first })
        let function = MySQLExplorerDetailsModel.Subject.routine(MySQLRoutineInfo(
            routine: RelationalRoutine(database: "shop", schema: "", name: "tax", kind: .function, comment: "What’s owed"),
            parameters: [MySQLRoutineParameter(position: 1, mode: "IN", name: "amount", type: "decimal(10,2)")], returns: "decimal(12,2)", definer: "admin@%",
            securityType: "DEFINER", dataAccess: "NO SQL", isDeterministic: true, sqlMode: "STRICT_TRANS_TABLES,NO_ZERO_DATE"))
        let functionNode = detailsNode(.function, "tax", inTable: false)
        let routine = Dictionary(MySQLExplorerFacts.properties(of: functionNode, subject: function) ?? [], uniquingKeysWith: { first, _ in first })
        let routineLists = MySQLExplorerFacts.lists(of: functionNode, subject: function)
        check("mysql explorer: a view's and a routine's Details say whose privileges they run with, their definer and SQL mode, with the view's query and the routine's parameters",
              view["Runs with"]?.contains("INVOKER") == true && view["Check option"] == "CASCADED" && view["Updatable"] == "No"
                  && MySQLExplorerFacts.code(of: detailsNode(.view, "v"), subject: viewSubject)?.text == "select 1 AS `one`" && routine["Returns"] == "decimal(12,2)"
                  && routine["Runs with"]?.contains("DEFINER") == true && routine["Data"] == "NO SQL" && routine["Deterministic"] == "Yes"
                  && routineLists.map(\.title) == ["Parameters", "SQL Mode"] && routineLists.first?.items.first?.detail == "decimal(10,2)"
                  && routineLists.last?.items.map(\.title) == ["STRICT_TRANS_TABLES", "NO_ZERO_DATE"],
              text(view) + " // " + text(routine))
        let event = MySQLExplorerDetailsModel.Subject.event(MySQLEventInfo(
            database: "shop", name: "purge", definer: "admin@%", schedule: .every(value: "1", field: "DAY", starts: "2026-01-01 03:00:00", ends: nil),
            status: "DISABLED", preservesOnCompletion: true, comment: "Off", body: "DELETE FROM kid"), scheduler: "OFF")
        let eventNode = detailsNode(.event, "purge", inTable: false)
        let eventRows = Dictionary(MySQLExplorerFacts.properties(of: eventNode, subject: event) ?? [], uniquingKeysWith: { first, _ in first })
        let database = MySQLExplorerDetailsModel.Subject.database(MySQLDatabaseDetails(
            info: MySQLDatabaseInfo(name: "shop", encryption: "NO"), isReadOnly: true, tables: 6, views: 2, procedures: 1, functions: 2, triggers: 1, events: 1,
            dataLength: 1_024, indexLength: 0))
        let databaseRows = Dictionary(MySQLExplorerFacts.properties(of: detailsNode(.database, "shop", inTable: false), subject: database) ?? [],
                                      uniquingKeysWith: { first, _ in first })
        let account = MySQLExplorerDetailsModel.Subject.account(
            MySQLAccount(name: MySQLAccountName(user: "jane"), plugin: .cachingSHA2, isLocked: true, passwordOptions: MySQLPasswordOptions(lifetime: .days(90)),
                         limits: MySQLResourceLimits(queriesPerHour: 100), tls: .ssl, roles: [MySQLRoleGrant(role: MySQLAccountName(user: "readers"), withAdminOption: true)]),
            settings: nil)
        let accountRows = Dictionary(MySQLExplorerFacts.properties(of: detailsNode(.user, "jane@%", inTable: false), subject: account) ?? [],
                                     uniquingKeysWith: { first, _ in first })
        check("mysql explorer: an event's, a database's and an account's Details say what they are: schedule and scheduler, counts and sizes, sign-in and roles",
              eventRows["Runs"] == "Every 1 day" && eventRows["State"] == "Off" && eventRows["Event scheduler"]?.hasPrefix("Off") == true
                  && eventRows["After its last run"] == "Kept (PRESERVE)" && eventRows["Last ran"] == "Never"
                  && MySQLExplorerFacts.code(of: eventNode, subject: event)?.text == "DELETE FROM kid" && databaseRows["Tables"] == "6"
                  && databaseRows["Read-only"]?.hasPrefix("Yes") == true && databaseRows["Encrypted"] == "New tables aren’t" && accountRows["Locked"]?.hasPrefix("Yes") == true
                  && accountRows["Expires"] == "After 90 days" && accountRows["Limits"] == "100 queries an hour" && accountRows["Roles"] == "readers@% (can grant it)"
                  && accountRows["TLS"] == "Required", [eventRows, databaseRows, accountRows].map(text).joined(separator: " // "))
        func comment(_ kind: MySQLExplorerKind, _ title: String, _ subject: MySQLExplorerDetailsModel.Subject, inTable: Bool = true) -> String? {
            MySQLExplorerFacts.comment(of: detailsNode(kind, title, inTable: inTable), subject: subject)
        }
        check("mysql explorer: only what MySQL keeps a comment on has one to change: tables, columns, routines and events",
              comment(.table, "kid", subject) == "Kids" && comment(.column, "name", subject) == "What it’s called" && comment(.column, "id", subject) == ""
                  && comment(.function, "tax", function, inTable: false) == "What’s owed" && comment(.event, "purge", event, inTable: false) == "Off"
                  && comment(.index, "by_name", subject) == nil && comment(.trigger, "kid_1", subject) == nil && comment(.view, "v", viewSubject) == nil
                  && comment(.column, "one", viewSubject) == nil && comment(.database, "shop", database, inTable: false) == nil && controller.explorerEditsDescriptions)
        let server = MySQLServerInfo(versionString: "8.4.13", hostName: "pug", sqlMode: "A,B", lowerCaseTableNames: 0, currentUser: "admin@%", tlsVersion: "TLSv1.3",
                                     tlsCipher: "TLS_AES_256_GCM_SHA384", superReadOnly: true)
        let serverRows = Dictionary(MySQLExplorerFacts.server(server, aurora: nil), uniquingKeysWith: { first, _ in first })
        let auroraRows = Dictionary(MySQLExplorerFacts.server(MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2")),
                                                              aurora: AuroraInstanceInfo(auroraVersion: "3.10.2", serverID: "pug-1", isWriter: false)),
                                    uniquingKeysWith: { first, _ in first })
        check("mysql explorer: a connection's Details have what the server said about itself, and on Aurora its version and the instance reached",
              serverRows["Version"] == "8.4.13" && serverRows["TLS"] == "TLSv1.3, TLS_AES_256_GCM_SHA384" && serverRows["Read-only"] == "Yes (super_read_only)"
                  && MySQLExplorerFacts.sqlMode(server.sqlMode).items.map(\.title) == ["A", "B"] && serverRows["Instance"] == nil && auroraRows["Version"] == "Aurora MySQL 3.10.2, MySQL 8.0.42"
                  && auroraRows["Instance"] == "pug-1 (reader)" && auroraRows["TLS"] == "None", text(serverRows) + " // " + text(auroraRows))
        let instance = RelationalExplorerNode(id: "cluster/instance:pug-2", kind: "instance", title: "pug-2", symbol: "cpu",
                                              badges: [RelationalExplorerBadge("Reader", style: .info), RelationalExplorerBadge("Connected")],
                                              values: ["role": "reader", "replica_lag_ms": "19.6"])
        let instanceRows = Dictionary(MySQLExplorerFacts.properties(of: instance, subject: nil) ?? [], uniquingKeysWith: { first, _ in first })
        check("mysql explorer: an Aurora instance's Details say its role, its lag and whether the connection reached it",
              instanceRows["Role"] == "Reader" && instanceRows["Replica lag"] == "20 ms" && instanceRows["Connected"]?.hasPrefix("Yes") == true, text(instanceRows))
        check("mysql explorer: until a node is read, its Details say what it is, and why it couldn't be read; folders keep the shared rows",
              MySQLExplorerFacts.properties(of: detailsNode(.table, "kid"), subject: nil, problem: "Gone.")?.map(\.1) == ["Table", "Gone."]
                  && MySQLExplorerFacts.properties(of: RelationalExplorerNode(id: "users", kind: "users", title: "Users", symbol: "person.2"), subject: nil) == nil)
        check("mysql explorer: a routine in the Details pane's dependencies goes by its name, without an empty schema's dot",
              RelationalExplorerNames.describe(.routine(RelationalRoutine(database: "shop", schema: "", name: "tax", kind: .function))) == "tax (function)"
                  && RelationalExplorerNames.describe(.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "p", kind: .procedure))) == "dbo.p (procedure)")
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas explorer` runs only this area's).
    static func checkMySQLExplorer(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await ensureMySQLSample(connection)
        let workspace = controller.workspace
        await connection.loadExplorerRoots()
        let roots = connection.explorerRoots ?? []
        check("mysql explorer: the explorer shows the catalog's tree: databases, users and roles, and no Aurora cluster on MySQL",
              ["databases", "users", "roles"].allSatisfy { kind in roots.contains { $0.kind == kind } } && !roots.contains { $0.kind == "cluster" },
              roots.map(\.kind).joined(separator: ", "))
        guard let databasesFolder = roots.first(where: { $0.kind == "databases" }), let usersFolder = roots.first(where: { $0.kind == "users" }) else { return }
        let databases = await mySQLChildren(of: databasesFolder, in: connection)
        check("mysql explorer: the system databases stay out of the tree unless the connection shows them",
              databases.contains { $0.database == "pugshop" } && !databases.contains { $0.kind == "systemDatabases" || $0.database == "mysql" },
              databases.map(\.title).joined(separator: ", "))
        guard let pugshop = databases.first(where: { $0.database == "pugshop" }) else { return }
        let folders = await mySQLChildren(of: pugshop, in: connection)
        check("mysql explorer: a database holds its tables, views, procedures, functions and events",
              ["tables", "views", "storedProcedures", "functions", "events"].allSatisfy { kind in folders.contains { $0.kind == kind } },
              folders.map(\.kind).joined(separator: ", "))
        guard let tablesFolder = folders.first(where: { $0.kind == "tables" }), let eventsFolder = folders.first(where: { $0.kind == "events" }),
              let proceduresFolder = folders.first(where: { $0.kind == "storedProcedures" }) else { return }
        let tables = await mySQLChildren(of: tablesFolder, in: connection)
        let events = await mySQLChildren(of: eventsFolder, in: connection)
        let procedures = await mySQLChildren(of: proceduresFolder, in: connection)
        guard let customers = tables.first(where: { $0.title == "customers" }), let event = events.first(where: { $0.title == "purge_old_reviews" }),
              let procedure = procedures.first(where: { $0.title == "top_products" }) else {
            check("mysql explorer: the sample's tables, events and procedures are listed", false,
                  (tables + events + procedures).map(\.title).joined(separator: ", "))
            return
        }

        let serverMenu = mySQLMenuTitles(controller, connection, nil)
        check("mysql explorer: a connection's menu has MySQL's server tools, and no Aurora cluster on MySQL",
              ["New Console", "New Database…", "Server Status", "Processes", "Locks", "Server Variables", "InnoDB Status", "Top Queries", "Server Logs", "Replication",
               "Accounts and Roles", "Disconnect"]
                  .allSatisfy(serverMenu.contains) && !serverMenu.contains("Aurora Cluster"), serverMenu.joined(separator: " | "))
        let databaseMenu = mySQLMenuTitles(controller, connection, pugshop)
        check("mysql explorer: a database's menu makes consoles, tables and events, opens its tools and drops it, with no schemas",
              ["New Console", "New", "New Event…", "Database Properties", "Privileges", "Show Diagram", "Script As", "Drop Database…"]
                  .allSatisfy(databaseMenu.contains) && !databaseMenu.contains("New Schema…"), databaseMenu.joined(separator: " | "))
        let tableMenu = mySQLMenuTitles(controller, connection, customers)
        check("mysql explorer: a table's menu opens its data and structure, scripts it, and renames, truncates, drops and maintains it",
              ["Open Table", "Structure", "Select Top Rows", "Show DDL", "Script As", "Show Dependencies", "Copy Name", "Rename Table…", "Truncate Table…",
               "Drop Table…", "Analyze Table…", "Optimize Table…", "Check Table…"].allSatisfy(tableMenu.contains), tableMenu.joined(separator: " | "))
        let scriptKinds = customers.target.map { MySQLScripting.scriptKinds(for: $0) } ?? []
        check("mysql explorer: Script As offers a table's CREATE, DROP, SELECT, INSERT, UPDATE and DELETE",
              [.create, .drop, .select, .insert, .update, .delete].allSatisfy(scriptKinds.contains), scriptKinds.map(\.displayName).joined(separator: ", "))
        let eventMenu = mySQLMenuTitles(controller, connection, event)
        check("mysql explorer: an event's menu turns it on or off, as it stands (the sample's is off)",
              eventMenu.contains("Enable Event") && controller.canPerform(#selector(MySQLWindowController.enableEvent(_:)))
                  && !controller.canPerform(#selector(MySQLWindowController.disableEvent(_:))), eventMenu.joined(separator: " | "))
        let procedureMenu = mySQLMenuTitles(controller, connection, procedure)
        check("mysql explorer: a procedure's menu runs it, changes it in a console and scripts it",
              ["Execute Procedure…", "Modify in Console", "Script As", "Drop Procedure…"].allSatisfy(procedureMenu.contains), procedureMenu.joined(separator: " | "))
        let usersMenu = mySQLMenuTitles(controller, connection, usersFolder)
        check("mysql explorer: users and roles open Accounts and Roles", usersMenu.contains("Accounts and Roles"), usersMenu.joined(separator: " | "))

        controller.explorer.searchFor("order")
        let searched = await waitFor(10) {
            if case .found = controller.explorer.search.states[connection.id] { true } else { false }
        }
        var found: [RelationalExplorerNode] = []
        if case .found(let nodes) = controller.explorer.search.states[connection.id] { found = nodes }
        check("mysql explorer: search finds tables, routines and columns by name across the databases",
              searched && found.contains { $0.title == "orders" } && found.contains { $0.title == "order_total" } && found.contains { $0.kind == "column" },
              found.prefix(10).map { "\($0.kind) \($0.title)" }.joined(separator: ", "))
        controller.explorer.clearSearch()

        await checkMySQLDetails(controller: controller, connection: connection, pugshop: pugshop, customers: customers)

        controller.explorer.select([.node(connection.id, customers)])
        controller.selectTopRows(nil)
        _ = await waitFor(10) { workspace.tabs.contains { $0.console != nil } }
        let topConsole = workspace.tabs.compactMap(\.console).last
        if let topConsole { quietMySQLConsole(topConsole) }
        let ran = await waitFor(15) { topConsole.map { !$0.isBusy && !$0.results.isEmpty } ?? false }
        check("mysql explorer: Select Top Rows opens a console with every column named, and runs it",
              ran && topConsole?.script.contains("LIMIT 1000") == true && topConsole?.results.first?.rows.count == 40,
              topConsole.map { String($0.script.prefix(120)) } ?? "no console")
        workspace.closeTabs { _ in true }

        await withMySQLScratch("explorer", in: controller, on: connection) { database, session in
            guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalExplorerChangeRunner(connection) else { return }
            func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }
            func run(_ statements: [String], together: Bool = false) async throws {
                try await runner.runChange(RelationalChange(dialectStatements: statements, mode: together ? .together : .eachOnItsOwn, database: database,
                                                            dialect: dialect))
            }
            func exists(_ table: String) async -> Bool {
                await mySQLValue("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\(database)' AND TABLE_NAME = '\(table)'", session: session) == "1"
            }
            try await run(["CREATE TABLE puggledb_t_parent (id INT PRIMARY KEY)",
                           "CREATE TABLE puggledb_t_child (id INT PRIMARY KEY, parent_id INT, CONSTRAINT puggledb_t_child_fk FOREIGN KEY (parent_id) REFERENCES puggledb_t_parent (id))",
                           "CREATE PROCEDURE puggledb_t_proc() SELECT 1"])

            let rename = try await dialect.explorerRenamePlan(.object(ref("puggledb_t_child"), .table), to: "puggledb_t_kid", session: session)
            try await run(rename.statements)
            let childGone = await !exists("puggledb_t_child")
            let kidThere = await exists("puggledb_t_kid")
            let renamed = childGone && kidThere
            check("mysql explorer: Rename renames a table with RENAME TABLE, saying what else names it",
                  rename.statements == ["RENAME TABLE `\(database)`.`puggledb_t_child` TO `\(database)`.`puggledb_t_kid`"] && !rename.notes.isEmpty
                      && !rename.runsInTransaction && renamed, rename.statements.joined(separator: "; "))
            let column = try await dialect.explorerRenamePlan(.other(kind: "column", database: database, schema: nil, name: "parent_id",
                                                                     parent: ref("puggledb_t_kid")), to: "parent_ref", session: session)
            try await run(column.statements)
            let columns = await mySQLValue("SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '\(database)' AND COLUMN_NAME = 'parent_ref'",
                                           session: session)
            check("mysql explorer: Rename renames a column with RENAME COLUMN",
                  column.statements.first?.hasSuffix("RENAME COLUMN `parent_id` TO `parent_ref`") == true && columns == "1",
                  column.statements.joined(separator: "; "))
            var refusals: [String] = []
            for target: RelationalDefinitionTarget in [.routine(RelationalRoutine(database: database, schema: "", name: "puggledb_t_proc", kind: .procedure)),
                                                       .other(kind: "database", database: database, schema: nil, name: database, parent: nil)] {
                do {
                    _ = try await dialect.explorerRenamePlan(target, to: "puggledb_t_other", session: session)
                } catch {
                    refusals.append(OpenConnection.message(error))
                }
            }
            check("mysql explorer: what MySQL can't rename (procedures, databases) is refused with what to do instead",
                  refusals.count == 2 && refusals[0].contains("Script As") && refusals[1].contains("RENAME TABLE"), refusals.joined(separator: " / "))

            let blocked = try await dialect.explorerDropPlan([.object(ref("puggledb_t_parent"), .table)], options: RelationalExplorerDropOptions(), session: session)
            var options = RelationalExplorerDropOptions()
            options.dropsReferencingForeignKeys = true
            let freeing = try await dialect.explorerDropPlan([.object(ref("puggledb_t_parent"), .table)], options: options, session: session)
            try await run(freeing.statements)
            let parentGone = await !exists("puggledb_t_parent")
            let kidKept = await exists("puggledb_t_kid")
            let freed = parentGone && kidKept
            check("mysql explorer: Drop lists other tables' foreign keys that point at a table, and can drop them first",
                  blocked.referencingForeignKeys.map(\.constraint) == ["puggledb_t_child_fk"] && blocked.statements.count == 1
                      && freeing.statements.first == "ALTER TABLE `\(database)`.`puggledb_t_kid` DROP FOREIGN KEY `puggledb_t_child_fk`" && freed,
                  freeing.statements.joined(separator: "; "))
            try await run(["CREATE TABLE puggledb_t_a (id INT PRIMARY KEY)",
                           "CREATE TABLE puggledb_t_b (id INT PRIMARY KEY, a_id INT, FOREIGN KEY (a_id) REFERENCES puggledb_t_a (id))"])
            let both = try await dialect.explorerDropPlan([.object(ref("puggledb_t_a"), .table), .object(ref("puggledb_t_b"), .table)],
                                                          options: RelationalExplorerDropOptions(), session: session)
            try await run(both.statements)
            let aGone = await !exists("puggledb_t_a")
            let bGone = await !exists("puggledb_t_b")
            let droppedBoth = aGone && bGone
            check("mysql explorer: tables dropped together go in a safe order, the one pointed at last",
                  both.statements == ["DROP TABLE `\(database)`.`puggledb_t_b`", "DROP TABLE `\(database)`.`puggledb_t_a`"] && droppedBoth,
                  both.statements.joined(separator: "; "))
            do {
                try await run(["CREATE TABLE puggledb_t_kept (id INT)", "CREATE TABLE puggledb_t_kept (id INT)", "CREATE TABLE puggledb_t_never (id INT)"])
                check("mysql explorer: a change stops at the statement that fails and says what was applied before it", false)
            } catch {
                let message = OpenConnection.message(error)
                let kept = await exists("puggledb_t_kept")
                let never = await exists("puggledb_t_never")
                let applied = kept && !never
                check("mysql explorer: a change stops at the statement that fails and says what was applied before it",
                      message.hasPrefix("Statement 1 was applied; statement 2 of 3 failed") && applied, message)
            }
        }
        closeMySQLTabs(controller, connection)
    }

    // MARK: The Details pane, live

    /// What the Details pane reads and shows for the sample's nodes, and a comment changed through its review.
    private static func checkMySQLDetails(controller: MySQLWindowController, connection: RelationalOpenConnection, pugshop: RelationalExplorerNode,
                                          customers: RelationalExplorerNode) async {
        let workspace = controller.workspace
        let shared = workspace.areaState("explorer.details") { RelationalDetailsModel() }
        let model = MySQLExplorerDetailsModel.of(workspace)
        /// Selects a node, reads its details as the pane does, and gives its rows.
        func show(_ node: RelationalExplorerNode) async -> [String: String] {
            controller.explorer.select([.node(connection.id, node)])
            let selection = RelationalTreeSelection.node(connection.id, node)
            await shared.load(selection, connection: connection, kind: controller, force: true)
            return Dictionary(controller.explorerProperties(for: selection, connection: connection) ?? [], uniquingKeysWith: { first, _ in first })
        }
        func text(_ rows: [String: String]) -> String { rows.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " | ") }
        func node(_ kind: MySQLExplorerKind, _ title: String, of object: String = "customers") async -> RelationalExplorerNode? {
            await DebugLaunchOptions.mySQLNode(kind, titled: title, object: object, database: "pugshop", in: connection)
        }
        // A read by the primary key, for the Performance Schema to count.
        if let session = connection.session { _ = try? await session.query("SELECT name FROM pugshop.customers WHERE id = 1", in: "") }
        let table = await show(customers)
        let lists = MySQLExplorerFacts.lists(of: customers, subject: model.subject(for: .node(connection.id, customers)))
        let primary = lists.first { $0.title == "Indexes" }?.items.first { $0.title == "PRIMARY" }?.detail ?? ""
        check("mysql explorer: the Details pane shows a table as MySQL keeps it, read once for the shared pane too",
              table["Engine"] == "InnoDB" && table["Rows"]?.hasPrefix("About ") == true && table["Character set"] == "utf8mb4" && table["Auto-increment"]?.hasPrefix("The next row gets ") == true
                  && table["Primary key"] == "id" && table["Referenced by"]?.contains("orders") == true && table["Data"] != nil
                  && shared.details?.object.ref == customers.object && shared.details?.columns.count == 15
                  && model.savedComment(for: .node(connection.id, customers)) == "People who shop for their pugs.", text(table) + (shared.detailsError ?? ""))
        check("mysql explorer: a table's lists have its columns, indexes (with their sizes and reads) and triggers",
              lists.first { $0.title == "Columns" }?.items.count == 15 && lists.first { $0.title == "Triggers" }?.items.map(\.title) == ["customers_before_update"]
                  && lists.first { $0.title == "Indexes" }?.items.first { $0.title == "customers_home_idx" }?.detail.hasPrefix("Spatial · home") == true
                  && primary.contains("KB") && (primary.contains(" read") || connection.mySQLServerInfo?.performanceSchema != true),
              lists.map { "\($0.title): " + $0.items.map { "\($0.title) (\($0.detail))" }.joined(separator: ", ") }.joined(separator: " // "))
        var shown: [String: [String: String]] = [:]
        var modes: [String: [String]] = [:]
        for (kind, title, object) in [(MySQLExplorerKind.column, "email_domain", "customers"), (.column, "home", "customers"), (.index, "customers_country_city_idx", "customers"),
                                      (.foreignKey, "order_items_order_fk", "order_items"), (.checkConstraint, "reviews_rating_check", "reviews"),
                                      (.trigger, "customers_before_update", "customers"), (.view, "big_spenders", ""), (.storedProcedure, "top_products", ""),
                                      (.function, "order_total", ""), (.event, "purge_old_reviews", "")] {
            guard let found = await node(kind, title, of: object) else { continue }
            shown[title] = await show(found)
            let lists = MySQLExplorerFacts.lists(of: found, subject: model.subject(for: .node(connection.id, found)))
            modes[title] = lists.first { $0.title == "SQL Mode" }?.items.map(\.title)
        }
        check("mysql explorer: the Details pane shows a column's generated expression, character set and spatial reference, and an index's parts with their distinct values",
              shown["email_domain"]?["Generated"]?.contains("virtual") == true && shown["email_domain"]?["Expression"]?.contains("substring_index") == true
                  && shown["email_domain"]?["Character set"] == "utf8mb4" && shown["home"]?["Spatial reference"] == "SRID 4326"
                  && shown["home"]?["Indexes"] == "customers_home_idx" && shown["customers_country_city_idx"]?["Part 1"]?.hasPrefix("country · ~") == true
                  && shown["customers_country_city_idx"]?["Part 2"]?.hasPrefix("city") == true && shown["customers_country_city_idx"]?["Visible"] == "Yes",
              ["email_domain", "home", "customers_country_city_idx"].map { text(shown[$0] ?? [:]) }.joined(separator: " // "))
        check("mysql explorer: the Details pane shows foreign keys, checks and triggers as they are on the server",
              shown["order_items_order_fk"]?["References"] == "orders (id)" && shown["order_items_order_fk"]?["On delete"] == "CASCADE"
                  && shown["reviews_rating_check"]?["Expression"]?.contains("between 1 and 5") == true && shown["reviews_rating_check"]?["Enforced"] == "Yes"
                  && shown["customers_before_update"]?["Fires"] == "BEFORE UPDATE, for each row" && modes["customers_before_update"]?.contains("STRICT_TRANS_TABLES") == true,
              ["order_items_order_fk", "reviews_rating_check", "customers_before_update"].map { text(shown[$0] ?? [:]) }.joined(separator: " // "))
        check("mysql explorer: the Details pane shows views, procedures, functions and events with their definer, security and SQL mode",
              shown["big_spenders"]?["Algorithm"] != nil && shown["big_spenders"]?["Definer"] != nil && shown["big_spenders"]?["Updatable"] == "No"
                  && shown["top_products"]?["Kind"] == "Stored procedure" && shown["top_products"]?["Data"] == "READS SQL DATA"
                  && shown["order_total"]?["Returns"] == "decimal(12,2)" && shown["order_total"]?["Runs with"]?.contains("DEFINER") == true
                  && modes["order_total"]?.contains("STRICT_TRANS_TABLES") == true && modes["purge_old_reviews"]?.contains("STRICT_TRANS_TABLES") == true
                  && shown["purge_old_reviews"]?["Runs"] == "Every 1 day"
                  && shown["purge_old_reviews"]?["State"] == "Off" && shown["purge_old_reviews"]?["After its last run"] == "Kept (PRESERVE)",
              ["big_spenders", "top_products", "order_total", "purge_old_reviews"].map { text(shown[$0] ?? [:]) }.joined(separator: " // "))
        if let procedure = await node(.storedProcedure, "top_products") {
            _ = await show(procedure)
            let parameters = MySQLExplorerFacts.lists(of: procedure, subject: model.subject(for: .node(connection.id, procedure))).first
            check("mysql explorer: a routine's parameters are listed with their direction and type",
                  parameters?.items.map { mySQLTypeText("\($0.title) \($0.detail)") } == ["how_many IN · int"], parameters?.items.map(\.detail).joined(separator: ", ") ?? "no list")
        }
        let database = await show(pugshop)
        check("mysql explorer: a database's Details say its defaults, what it holds and how big it is",
              database["Character set"] == "utf8mb4" && database["Views"] == "2"
                  // MariaDB's sample has four more tables (a versioned one among them), in MariaDB's own collation.
                  && database["Collation"] == (runsMariaDB ? "utf8mb4_uca1400_ai_ci" : "utf8mb4_0900_ai_ci") && database["Tables"] == (runsMariaDB ? "10" : "6")
                  && database["Procedures"] == "1" && database["Functions"] == "2" && database["Triggers"] == "1" && database["Events"] == "1", text(database))
        if let user = connection.mySQLServerInfo?.currentUser, let account = await node(.user, user) {
            let rows = await show(account)
            check("mysql explorer: a user's Details say how it signs in and what it may do",
                  rows["Kind"] == "User" && rows["Signs in with"]?.contains("password") == true && rows["Locked"] == "No" && rows["TLS"] != nil, text(rows))
        } else {
            check("mysql explorer: a user's Details say how it signs in and what it may do", false, "the account isn’t listed")
        }
        if let server = connection.mySQLServerInfo {
            let facts = Dictionary(MySQLExplorerFacts.server(server, aurora: nil), uniquingKeysWith: { first, _ in first })
            check("mysql explorer: a connection's Details have the server's own facts",
                  facts["Version"] == server.versionString && facts["Account"] == server.currentUser && facts["TLS"]?.hasPrefix("TLSv1") == true, text(facts))
        }
        let index = lists.first { $0.title == "Indexes" }?.items.first { $0.title == "customers_home_idx" }
        controller.explorer.select([.node(connection.id, customers)])
        var revealed = false
        if let target = index?.target { revealed = await controller.revealDetail(target, in: .indexes, of: customers, connection: connection) }
        check("mysql explorer: an index in a table's Details shows in the sidebar, under its table",
              revealed && workspace.treeSelection?.node?.title == "customers_home_idx" && workspace.treeSelection?.node?.kind == "index")

        // Comments, through the review that shows the SQL.
        await withMySQLScratch("details", in: controller, on: connection) { database, session in
            let table = RelationalObjectRef(database: database, schema: "", name: "puggledb_t_notes")
            for statement in ["CREATE TABLE puggledb_t_notes (id INT PRIMARY KEY, body VARCHAR(40) NOT NULL DEFAULT 'x' COMMENT 'old')",
                              "CREATE PROCEDURE puggledb_t_count() SELECT COUNT(*) FROM puggledb_t_notes",
                              "CREATE EVENT puggledb_t_tidy ON SCHEDULE EVERY 1 DAY DISABLE DO DELETE FROM puggledb_t_notes"] {
                _ = try await session.execute(statement, in: database)
            }
            // The tree was read before the scratch database was made.
            if let folder = connection.explorerRoots?.first(where: { $0.kind == "databases" }) { connection.forgetChildren(of: folder.id) }
            var saved: [String] = []
            var scripts: [String] = []
            for (kind, title) in [(MySQLExplorerKind.table, "puggledb_t_notes"), (.column, "body"), (.storedProcedure, "puggledb_t_count"), (.event, "puggledb_t_tidy")] {
                guard let found = await DebugLaunchOptions.mySQLNode(kind, titled: title, object: table.name, database: database, in: connection) else { continue }
                let selection = RelationalTreeSelection.node(connection.id, found)
                _ = await show(found)
                model.comment = "It’s noted"
                guard let review = await model.review(found, connection: connection) else { continue }
                scripts.append(review.change.script)
                if await review.run() {
                    await shared.load(selection, connection: connection, kind: controller, force: true)
                    saved.append(model.savedComment(for: selection) ?? "none")
                }
            }
            // Every change's SQL starts with its wait for locks.
            let wait = MySQLDialect(server: nil).changeLockSetup.map { $0 + ";\n" }.joined()
            check("mysql explorer: a table's, a column's, a procedure's and an event's comment is saved by the SQL shown, and read back",
                  saved == Array(repeating: "It’s noted", count: 4) && scripts.count == 4 && scripts[0].contains("COMMENT = 'It’s noted'")
                      && scripts[1].contains("COMMENT 'It’s noted'") && scripts[1].contains("'x'") && scripts[2].hasPrefix(wait + "ALTER PROCEDURE")
                      && scripts[3].hasPrefix(wait + "ALTER EVENT"), scripts.joined(separator: " // ") + " / " + saved.joined(separator: ", "))
        }
        controller.explorer.select([.node(connection.id, customers)])
    }

    /// A node's children, read again from the server.
    static func mySQLChildren(of node: RelationalExplorerNode, in connection: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        connection.forgetChildren(of: node.id)
        await connection.loadChildren(of: node)
        return connection.explorerChildren[node.id] ?? []
    }

    /// The titles of a row's context menu (the connection's for nil), with the row selected first as a right-click does.
    static func mySQLMenuTitles(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, _ node: RelationalExplorerNode?) -> [String] {
        let item = node.map { RelationalExplorerItem(key: RelationalExplorerItem.nodeKey(connection.id, $0.id), kind: .node(connection.id, $0)) }
            ?? RelationalExplorerItem(key: RelationalExplorerItem.connectionKey(connection.id), kind: .connection(connection.id))
        if let selection = item.selection { controller.explorer.select([selection]) }
        let menu = NSMenu()
        controller.explorer.build(menu, for: item)
        return menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
    }
}
#endif
