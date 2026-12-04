import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB's catalog, explorer, table changes, filters, row changes and transfers on the live servers, with the pug shop
/// sample and scratch databases.
@Suite("Live: MariaDB catalog", .enabled(if: MariaDBClientLive.hasServers), .serialized, .timeLimit(.minutes(10)))
struct LiveMariaDBCatalogTests {
    static func ref(_ name: String, in database: String = "pugshop") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: "", name: name)
    }

    /// Runs `body` with an admin session on `server` and a scratch database made for it, removed after.
    static func withScratch(_ name: String, on server: MariaDBClientLive.Server,
                            _ body: (any MySQLSession, String) async throws -> Void) async throws {
        let session = try await MariaDBClientLive.session(server)
        let database = "puggledb_t_" + name
        _ = try await session.execute("DROP DATABASE IF EXISTS `\(database)`", in: "")
        _ = try await session.execute("CREATE DATABASE `\(database)`", in: "")
        do {
            try await body(session, database)
        } catch {
            _ = try? await session.execute("DROP DATABASE IF EXISTS `\(database)`", in: "")
            await session.disconnect()
            throw error
        }
        _ = try await session.execute("DROP DATABASE IF EXISTS `\(database)`", in: "")
        await session.disconnect()
    }

    @Test("The sample reads as MariaDB has it: a sequence, a system-versioned table keyed without its row end, JSON, UUID and INET6 columns, an invisible default, column checks without JSON's, and SHOW CREATE SEQUENCE: catches MariaDB's catalog read as MySQL's")
    func sample() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let reader = MySQLCatalogReader(server: session.server)
            let objects = try await reader.objects(in: "", database: "pugshop", session: session)
            #expect(objects.first { $0.ref.name == "gift_card_numbers" }?.kind == .sequence, "\(server)")
            let rates = try #require(objects.first { $0.ref.name == "shipping_rates" })
            #expect(rates.kind == .table && rates.traits.contains(.temporal), "\(server)")

            let customers = try await reader.mysqlDetails(of: Self.ref("customers"), session: session)
            #expect(customers.details.columns.first { $0.name == "preferences" }?.type.category == .json, "\(server)")
            #expect(customers.details.columns.first { $0.name == "home" }?.type.name.lowercased() == "point srid 4326", "\(server)")
            #expect(!customers.details.constraints.contains { $0.kind == .check && $0.name == "preferences" }, "\(server)")

            let cards = try await reader.mysqlDetails(of: Self.ref("gift_cards"), session: session)
            let pin = try #require(cards.columnFacts.first { $0.name == "pin" })
            #expect(pin.isInvisible && pin.defaultValue == "0000" && !pin.hasExpressionDefault, "\(server)")
            let number = try #require(cards.columnFacts.first { $0.name == "card_number" })
            #expect(number.hasExpressionDefault && number.defaultValue?.lowercased().hasPrefix("nextval(") == true, "\(server)")
            #expect(cards.details.columns.first { $0.name == "id" }?.type.category == .uuid, "\(server)")
            #expect(cards.details.constraints.contains { $0.kind == .check && $0.definition.contains("balance") }, "\(server)")

            let visits = try await reader.mysqlDetails(of: Self.ref("site_visits"), session: session)
            #expect(visits.details.columns.filter { $0.type.category == .network }.count == 2, "\(server)")

            let history = try await reader.mysqlDetails(of: Self.ref("shipping_rates"), session: session)
            #expect(history.systemVersioning != nil && history.details.properties["System versioning"] != nil, "\(server)")
            let key = try #require(history.details.constraints.first { $0.kind == .primaryKey })
            #expect(key.columns == ["country"], "\(server): \(key.columns)")
            #expect(history.columnFacts.first { $0.name == "valid_until" }?.systemTime == .rowEnd, "\(server)")

            let sequence = try await reader.mysqlDetails(of: Self.ref("gift_card_numbers"), session: session)
            let info = try #require(sequence.sequence)
            #expect(info.start == "5001" && info.increment == "7" && info.cache == "10" && !info.cycles, "\(server)")
            #expect(info.dataType == (session.server.isMariaDB(from: 11, 5) ? "int unsigned" : "bigint"), "\(server)")
            #expect(sequence.createStatement.uppercased().hasPrefix("CREATE SEQUENCE"), "\(server)")
            let shown = try await reader.definition(of: .object(Self.ref("gift_card_numbers"), .sequence), session: session)
            #expect(shown.uppercased().contains("CREATE SEQUENCE"), "\(server)")

            if session.server.mariaDBHasVectors {
                let embeddings = try await reader.mysqlDetails(of: Self.ref("product_embeddings"), session: session)
                #expect(embeddings.details.columns.first { $0.name == "embedding" }?.type.category == .vector, "\(server)")
                let index = try #require(embeddings.indexFacts.first { $0.name == "product_embeddings_vector_idx" })
                #expect(MySQLCatalogKeys.definition(index, table: Self.ref("product_embeddings"), server: session.server).hasPrefix("CREATE VECTOR INDEX"), "\(server)")
            }

            let tree = MySQLExplorerTree(server: session.server, options: MySQLExplorerOptions(showsAllDatabases: true, showsSystemDatabases: false))
            let roots = try await tree.roots(session: session)
            let databases = try await tree.children(of: roots[0], session: session)
            let shop = try #require(databases.first { $0.title == "pugshop" })
            let folders = try await tree.children(of: shop, session: session)
            let sequences = try #require(folders.first { $0.kind == "sequences" }, "\(server): \(folders.map(\.kind))")
            #expect(try await tree.children(of: sequences, session: session).map(\.title) == ["gift_card_numbers"], "\(server)")
            let tables = try await tree.children(of: try #require(folders.first { $0.kind == "tables" }), session: session)
            #expect(tables.contains { $0.title == "shipping_rates" } && !tables.contains { $0.title == "gift_card_numbers" }, "\(server)")

            // A copy tells servers and tables apart by the connections' MariaDB identity.
            let identity = try await LiveMySQLTransfer.query(MySQLTransferTypes.serverIdentitySQL(session.server), in: "pugshop", session: session)
            let again = try await LiveMySQLTransfer.query(MySQLTransferTypes.serverIdentitySQL(session.server), in: "pugshop", session: session)
            #expect(identity.count == 1 && identity == again && identity.first?.contains(nil) == false, "\(server): \(identity)")
            let table = try await LiveMySQLTransfer.query(MySQLTransferTypes.identitySQL(for: Self.ref("gift_cards"), server: session.server), in: "pugshop", session: session)
            #expect(table.count == 1 && table.first?.contains(nil) == false, "\(server): \(table)")
            await session.disconnect()
        }
    }

    @Test("Table changes run on MariaDB: a column added to a system-versioned table keeps its history, a JSON column added and changed, a column's CHECK kept through a change, column CHECKs dropped by the structure, the explorer's Drop and Script as, a table's CHECK dropped, a vector index made from 11.7, and a view's uses read from its definition: catches MySQL's syntax refused, or history thrown away")
    func tableChanges() async throws {
        for server in MariaDBClientLive.servers {
            try await Self.withScratch("ma_catalog_ddl", on: server) { session, database in
                let setup = [
                    "CREATE TABLE prices (sku VARCHAR(10) PRIMARY KEY, cents INT NOT NULL CHECK (cents > 0), qty INT NOT NULL DEFAULT 1 CHECK (qty >= 0), "
                        + "units INT NOT NULL DEFAULT 1 CHECK (units > 0), CONSTRAINT cents_small CHECK (cents < 100000)) WITH SYSTEM VERSIONING",
                    "INSERT INTO prices (sku, cents) VALUES ('a', 100)", "UPDATE prices SET cents = 120 WHERE sku = 'a'",
                    "CREATE VIEW cheap AS SELECT p.sku FROM prices p WHERE p.cents < 500", "CREATE VIEW cheapest AS SELECT sku FROM cheap",
                ]
                for statement in setup { _ = try await session.execute(statement, in: database) }
                let dialect = MySQLDialect(server: session.server)
                let reader = MySQLCatalogReader(server: session.server)
                var details = try await reader.mysqlDetails(of: Self.ref("prices", in: database), session: session).details
                let add = dialect.plan([.addColumn(RelationalColumnDraft(name: "note", type: "varchar(20)"))], for: details)
                #expect(add.statements.allSatisfy { $0.hasPrefix("SET STATEMENT system_versioning_alter_history = KEEP FOR ") }, "\(server): \(add.statements)")
                for statement in add.statements { _ = try await session.execute(statement, in: database) }
                details = try await reader.mysqlDetails(of: Self.ref("prices", in: database), session: session).details
                for edit: RelationalTableEdit in [.addColumn(RelationalColumnDraft(name: "doc", type: "json")), .setComment(column: "doc", text: "made")] {
                    let plan = dialect.plan([edit], for: details)
                    for statement in plan.statements { _ = try await session.execute(statement, in: database) }
                    details = try await reader.mysqlDetails(of: Self.ref("prices", in: database), session: session).details
                }
                #expect(details.columns.first { $0.name == "doc" }.map { $0.type.name == "json" && $0.comment == "made" } == true, "\(server)")
                let comment = dialect.plan([.setComment(column: "cents", text: "in cents")], for: details)
                for statement in comment.statements { _ = try await session.execute(statement, in: database) }
                details = try await reader.mysqlDetails(of: Self.ref("prices", in: database), session: session).details
                #expect(details.constraints.contains { $0.kind == .check && $0.name == "cents" && $0.columns == ["cents"] }, "\(server): \(comment.statements)")
                for name in ["cents_small", "cents"] {
                    let drop = dialect.plan([.dropConstraint(name: name)], for: details)
                    for statement in drop.statements { _ = try await session.execute(statement, in: database) }
                    details = try await reader.mysqlDetails(of: Self.ref("prices", in: database), session: session).details
                }
                // DROP CONSTRAINT doesn't reach a column's CHECK: the explorer's Drop and Script as write the column again.
                let prices = Self.ref("prices", in: database)
                await #expect(throws: (any Error).self, "\(server)") {
                    for statement in dialect.drop(.constraint(prices, "qty"), cascade: false) { _ = try await session.execute(statement, in: database) }
                }
                for statement in try await dialect.dropStatements(for: .constraint(prices, "qty"), cascade: false, session: session) {
                    _ = try await session.execute(statement, in: database)
                }
                let target = RelationalDefinitionTarget.other(kind: MySQLExplorerKind.checkConstraint.rawValue, database: database, schema: nil, name: "units", parent: prices)
                let script = try await dialect.script(.drop, for: target, options: RelationalScriptOptions(), session: session)
                #expect(script.contains("ALTER TABLE `prices`") && script.contains("MODIFY COLUMN `units`"), "\(server): \(script)")
                _ = try await session.execute(script, in: database)
                details = try await reader.mysqlDetails(of: prices, session: session).details
                let all = try await LiveMySQLTransfer.query("SELECT COUNT(*) FROM prices FOR SYSTEM_TIME ALL", in: database, session: session)
                #expect(all == [["2"]], "\(server)")
                details = try await reader.mysqlDetails(of: Self.ref("prices", in: database), session: session).details
                #expect(details.columns.contains { $0.name == "note" } && !details.constraints.contains { $0.kind == .check }, "\(server)")

                let uses = try await dialect.dependencies(of: .object(Self.ref("cheapest", in: database), .view), session: session)
                #expect(uses.uses == [.object(Self.ref("cheap", in: database), .view)], "\(server): \(uses.uses)")
                let usedBy = try await dialect.dependencies(of: .object(Self.ref("prices", in: database), .table), session: session)
                #expect(usedBy.usedBy.contains(.object(Self.ref("cheap", in: database), .view)), "\(server): \(usedBy.usedBy)")

                if session.server.mariaDBHasVectors {
                    _ = try await session.execute("CREATE TABLE vecs (id INT PRIMARY KEY, v VECTOR(3) NOT NULL)", in: database)
                    let index = RelationalIndexDraft(name: "vecs_v", keys: [RelationalIndexKey(column: "v")], method: "VECTOR")
                    for statement in dialect.createIndex(index, on: Self.ref("vecs", in: database)) { _ = try await session.execute(statement, in: database) }
                    let made = try await reader.mysqlDetails(of: Self.ref("vecs", in: database), session: session)
                    #expect(made.indexFacts.contains { $0.name == "vecs_v" }, "\(server)")
                }
            }
        }
    }

    @Test("Rows change and filter on MariaDB by its own forms: a keyless table found by exact text, JSON and vectors written and read back, a case-insensitive pattern: catches utf8mb4_0900_bin, CAST(… AS JSON), STRING_TO_VECTOR or REGEXP_LIKE refused")
    func rows() async throws {
        for server in MariaDBClientLive.servers {
            try await Self.withScratch("ma_catalog_rows", on: server) { session, database in
                let vector = session.server.mariaDBHasVectors ? ", v VECTOR(2) NULL" : ""
                _ = try await session.execute("CREATE TABLE loose (name VARCHAR(20), doc JSON\(vector))", in: database)
                _ = try await session.execute("INSERT INTO loose (name, doc) VALUES ('Ab', '{\"a\": 1}'), ('ab ', '{\"a\": 1}')", in: database)
                let dialect = MySQLDialect(server: session.server)
                // A value's sentence names the server the session reached.
                let nan = dialect.values.problem(with: "NaN", for: MySQLValueCodec.columnType(forTypeName: "decimal(5,2)", collation: nil)) ?? ""
                #expect(nan.hasPrefix("MariaDB") && !nan.contains("MySQL"), "\(server): \(nan)")
                let details = try await MySQLCatalogReader(server: session.server).mysqlDetails(of: Self.ref("loose", in: database), session: session).details
                #expect(details.columns.first { $0.name == "doc" }?.type.category == .json, "\(server)")
                let key = RelationalRowChanges.RowKey(values: ["name": "Ab", "doc": "{\"a\": 1}"])
                var update: [ScalarName: String?] = ["doc": "{\"a\": 3}"]
                if !vector.isEmpty { update["v"] = "[1.5,2]" }
                let changes = RelationalRowChanges(updates: [key: update])
                for statement in try dialect.rowChangeStatements(changes, table: details, literals: false) {
                    _ = try await session.execute(statement.sql, parameters: statement.parameters, in: database)
                }
                let read = try await LiveMySQLTransfer.query("SELECT name, doc FROM loose ORDER BY doc", in: database, session: session)
                // The column's collation takes the two names for one; only the exact comparison tells them apart.
                #expect(read == [["ab ", "{\"a\": 1}"], ["Ab", "{\"a\": 3}"]], "\(server): \(read)")

                let types = RelationalColumnTypes(details.columns.map { ($0.name, $0.type) })
                func names(_ condition: RelationalCondition) async throws -> [String] {
                    let clause = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: types)
                    let query = RelationalTableQuery(object: Self.ref("loose", in: database), whereClause: clause, orderBy: "name")
                    return try await session.query(dialect.selectSQL(query), in: database).rows.compactMap { $0.first ?? nil }
                }
                #expect(try await names(RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["^AB$"])) == ["Ab"], "\(server)")
                #expect(try await names(RelationalCondition(column: "doc", values: ["{\"a\": 1}"])) == ["ab "], "\(server)")
                if !vector.isEmpty {
                    #expect(try await names(RelationalCondition(column: "v", values: ["[1.5,2]"])) == ["Ab"], "\(server)")
                    #expect(try await names(RelationalCondition(column: "v", op: .contains, values: ["1.5"])) == ["Ab"], "\(server)")
                    // MariaDB's results give a vector as its bytes (they don't name the type), which a change writes back
                    // as those bytes: in the keyless table's key, and as the value, beside a vector written as text.
                    for (literals, value) in [(false, "[3,4]"), (true, "[5,6]")] {
                        for asShown in [false, true] {
                            let shown = try #require(try await session.query("SELECT v FROM loose WHERE CAST(name AS BINARY) = 'Ab'", in: database).rows.first?.first ?? nil)
                            #expect(shown.hasPrefix("0x"), "\(server): \(shown)")
                            #expect(dialect.values.problem(with: shown, for: try #require(details.columns.first { $0.name == "v" }?.type)) == nil, "\(server)")
                            let key = RelationalRowChanges.RowKey(values: ["name": "Ab", "doc": "{\"a\": 3}", "v": shown])
                            let written = RelationalRowChanges(updates: [key: ["v": asShown ? shown : value]])
                            for statement in try dialect.rowChangeStatements(written, table: details, literals: literals) {
                                _ = try await session.execute(statement.sql, parameters: statement.parameters, in: database)
                            }
                            let back = try await LiveMySQLTransfer.query("SELECT VEC_ToText(v) FROM loose WHERE CAST(name AS BINARY) = 'Ab'", in: database, session: session)
                            #expect(back == [[value]], "\(server), literals \(literals), as shown \(asShown): \(back)")
                        }
                    }
                }
                // A JSON column a query's result gave keeps its kind through its nativeID, as a change writes it back.
                let docType = try #require(try await session.query("SELECT doc FROM loose", in: database).columns.first?.type)
                #expect(MySQLTypeInfo(columnType: docType).category == .json, "\(server): \(docType.nativeID)")
            }
        }
    }

    @Test("A MariaDB database dumps with its sequence and system-versioned table and restores into another, whose default takes its own sequence: catches a sequence or a versioned table left out, a sequence that starts again, or a default still taking the first database's")
    func dumpAndRestore() async throws {
        for server in MariaDBClientLive.servers {
            try await Self.withScratch("ma_catalog_into", on: server) { session, into in
                try await RelationalTransferTest.withFolder { folder in
                    let file = folder.appendingPathComponent("dump.sql")
                    let report = try await MySQLDatabaseDump(scope: .database("pugshop"), file: file).run(session: session)
                    #expect(report.issues.isEmpty, "\(server): \(report.issues)")
                    let text = try String(contentsOf: file, encoding: .utf8)
                    #expect(text.contains("DO SETVAL(`gift_card_numbers`") && text.contains("this dump has only the current ones"), "\(server)")
                    let outcome = try await MySQLScriptRestore(script: .file(file), database: into).run(session: session)
                    #expect(outcome.failed == 0, "\(server): \(outcome.summary)")
                    let types = try await LiveMySQLTransfer.query("SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() "
                                                                  + "AND TABLE_NAME IN ('gift_card_numbers', 'shipping_rates') ORDER BY TABLE_NAME", in: into, session: session)
                    #expect(types == [["gift_card_numbers", "SEQUENCE"], ["shipping_rates", "SYSTEM VERSIONED"]], "\(server): \(types)")
                    let counts = try await LiveMySQLTransfer.query("SELECT (SELECT COUNT(*) FROM gift_cards), (SELECT COUNT(*) FROM shipping_rates)", in: into, session: session)
                    #expect(counts == [["12", "8"]], "\(server): \(counts)")
                    let next = try await LiveMySQLTransfer.query("SELECT NEXTVAL(gift_card_numbers) > 5001 + 7 * 11", in: into, session: session)
                    #expect(next == [["1"]], "\(server)")
                    #expect(text.contains("DEFAULT nextval(`gift_card_numbers`)") && !text.contains("nextval(`pugshop`."), "\(server)")
                    let defaults = try await LiveMySQLTransfer.query("SELECT COLUMN_DEFAULT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() "
                                                                     + "AND TABLE_NAME = 'gift_cards' AND COLUMN_NAME = 'card_number'", in: into, session: session)
                    #expect(defaults.first?.first??.contains("`\(into)`.`gift_card_numbers`") == true, "\(server): \(defaults)")
                }
            }
        }
    }
}
