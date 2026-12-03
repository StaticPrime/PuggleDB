import Foundation
import Testing
@testable import PuggleDBKit

/// The query writers’ T-SQL run against real servers, each test in a scratch database of its own.
@Suite("Live: SQL Server query writing", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerQueryLiveTests {
    /// `dbo.Orders` with an identity key, both kinds of text, numbers, a date, bytes, a row version and a computed column.
    static let createOrders = """
        CREATE TABLE dbo.Orders (
            id int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_Orders PRIMARY KEY,
            name nvarchar(40) NULL,
            code varchar(10) NULL,
            total decimal(10, 2) NOT NULL CONSTRAINT DF_Orders_total DEFAULT (0),
            active bit NULL,
            created datetime NULL,
            data varbinary(16) NULL,
            rv rowversion,
            doubled AS (total * 2)
        );
        """

    /// The details the catalog gives for `dbo.Orders`, as row editing receives them.
    static func ordersDetails(_ database: String, triggers: [RelationalTrigger] = [], key: Bool = true) -> RelationalTableDetails {
        var details = SQLServerQueryTables.ordersDetails(triggers: triggers, primaryKey: key)
        details.object.ref.database = database
        details.columns.removeAll { ["notes", "spec"].contains($0.name) }
        details.columns[5].type = RelationalColumnType(name: "varbinary(16)", category: .binary)
        return details
    }

    private static func object(_ database: String, _ name: String = "Orders") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: "dbo", name: name)
    }

    /// Runs the statements in one transaction on a connection of their own, rolled back when one fails, and returns
    /// each statement’s results.
    private static func save(_ statements: [(sql: String, parameters: [RelationalParameter])], session: any SQLServerSession, database: String,
                             before: [String] = []) async throws -> [[RelationalResult]] {
        let connection = try await session.openConnection(to: database)
        let verbs = SQLServerDialect(server: session.server).transactionVerbs
        do {
            for statement in before { _ = try await connection.execute(statement) }
            _ = try await connection.execute(verbs.begin)
            var results: [[RelationalResult]] = []
            for statement in statements {
                results.append(try await connection.execute(statement.sql, parameters: statement.parameters))
            }
            _ = try await connection.execute(verbs.commit)
            await connection.close()
            return results
        } catch {
            _ = try? await connection.execute(verbs.rollback)
            await connection.close()
            throw error
        }
    }

    private static func ids(_ result: RelationalResult) -> [String] {
        result.rows.map { result.value("id", in: $0) ?? "" }
    }

    // MARK: Pages and the builder

    @Test("Pages, counts and whole selects run as written, and pages ordered by a sort that isn’t unique never overlap: catches OFFSET without an ORDER BY")
    func pages() async throws {
        try await SQLServerLive.withScratchDatabase("query_pages") { session, database in
            _ = try await session.execute(Self.createOrders, in: database)
            _ = try await session.execute("INSERT INTO dbo.Orders (name, total) SELECT TOP (25) N'n', 5 FROM sys.all_objects", in: database)
            let dialect = SQLServerDialect(server: session.server)
            var seen: [String] = []
            for offset in stride(from: 0, to: 30, by: 10) {
                let query = RelationalTableQuery(object: Self.object(database), orderBy: "total DESC", columns: ["name"])
                seen += Self.ids(try await session.query(dialect.pageSQL(query, offset: offset, limit: 10, identity: ["id"]), in: database))
            }
            #expect(seen.count == 25 && Set(seen).count == 25)
            let unsorted = try await session.query(dialect.pageSQL(RelationalTableQuery(object: Self.object(database)), offset: 20, limit: 10, identity: []),
                                                   in: database)
            #expect(unsorted.rows.count == 5)
            let filtered = RelationalTableQuery(object: Self.object(database), whereClause: "WHERE id <= 3 -- the first three", orderBy: "id DESC")
            #expect(try await session.query(dialect.countSQL(filtered), in: database).rows.first?.first == "3")
            #expect(Self.ids(try await session.query(dialect.selectSQL(filtered), in: database)) == ["3", "2", "1"])
        }
    }

    @Test("The builder’s conditions find the rows they say: % and _ as characters, IS TRUE, a date read as text, bytes and ASCII varchar: catches 50% matching 5000")
    func builder() async throws {
        try await SQLServerLive.withScratchDatabase("query_builder") { session, database in
            _ = try await session.execute(Self.createOrders, in: database)
            _ = try await session.execute("""
                INSERT INTO dbo.Orders (name, code, total, active, created, data) VALUES
                    (N'50% off', 'AB', 10, 1, '2024-05-08T10:00:00', 0x0A0B),
                    (N'5000 off', 'AB_1', 20, 0, '2023-01-02T00:00:00', 0x0C),
                    (N'a_b [x]', 'Zé', 30, NULL, NULL, NULL);
                """, in: database)
            let dialect = SQLServerDialect(server: session.server)
            let types = Dictionary(Self.ordersDetails(database).columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
            func ids(_ conditions: RelationalCondition...) async throws -> [String] {
                let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: conditions.map(RelationalConditionItem.condition)))
                let query = builder.tableQuery(for: Self.object(database), types: types, using: dialect)
                return Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: query.object, whereClause: query.whereClause,
                                                                                               orderBy: "id")), in: database))
            }
            #expect(try await ids(RelationalCondition(column: "name", op: .contains, values: ["50%"])) == ["1"])
            #expect(try await ids(RelationalCondition(column: "name", op: .contains, values: ["_b ["])) == ["3"])
            #expect(try await ids(RelationalCondition(column: "active", op: .isTrue)) == ["1"])
            #expect(try await ids(RelationalCondition(column: "active", op: .isFalse)) == ["2"])
            #expect(try await ids(RelationalCondition(column: "created", op: .startsWith, values: ["2024-05-08"])) == ["1"])
            #expect(try await ids(RelationalCondition(column: "data", values: ["0x0A0B"])) == ["1"])
            #expect(try await ids(RelationalCondition(column: "code", values: ["AB"])) == ["1"])
            #expect(try await ids(RelationalCondition(column: "code", values: ["Zé"])) == ["3"])
            #expect(try await ids(RelationalCondition(column: "total", op: .between, values: ["15", "30"]), RelationalCondition(column: "id", op: .notIn, values: ["3"]))
                == ["2"])
            #expect(try await ids(RelationalCondition(column: "created", op: .isNull)) == ["3"])
            // The writer’s text reads back as the same rows.
            let text = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "name", op: .contains, values: ["50%"]))]),
                                           types: types)
            #expect(dialect.readConditions(text).items.first?.condition?.values == ["50%"])
        }
    }

    @Test("Regular expressions run on SQL Server 2025 and keys on 2022 and later, as the dialect offers them: catches an operator offered where it fails")
    func versionedOperators() async throws {
        for server in [SQLServerLive.Server.sql2022, .sql2025] where SQLServerLive.isAvailable(server) {
            try await SQLServerLive.withScratchDatabase("query_operators", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE dbo.Docs (id int PRIMARY KEY, name nvarchar(40), doc nvarchar(max))", in: database)
                _ = try await session.execute("INSERT INTO dbo.Docs VALUES (1, N'Apple', N'{\"first name\":1}'), (2, N'banana', N'{\"x\":2}')", in: database)
                let dialect = SQLServerDialect(server: session.server)
                func ids(_ condition: RelationalCondition) async throws -> [String] {
                    let clause = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: [:])
                    return Self.ids(try await session.query("SELECT id FROM dbo.Docs WHERE \(clause) ORDER BY id", in: database))
                }
                #expect(dialect.conditionOperators.contains(.hasKey))
                #expect(try await ids(RelationalCondition(column: "doc", op: .hasKey, values: ["first name"])) == ["1"])
                if dialect.conditionOperators.contains(.matchesRegex) {
                    #expect(try await ids(RelationalCondition(column: "name", op: .matchesRegex, values: ["^[A-Z]"])) == ["1"])
                    #expect(try await ids(RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["^b"])) == ["2"])
                } else {
                    #expect(session.server.majorVersion < 17)
                }
            }
        }
    }

    // MARK: Row changes

    @Test("Edits save by key with OUTPUT returning the stored row, an identity value with IDENTITY_INSERT, and a vanished row fails the save: catches a save that silently changes nothing")
    func rowChangesByKey() async throws {
        try await SQLServerLive.withScratchDatabase("query_rows_key") { session, database in
            _ = try await session.execute(Self.createOrders, in: database)
            _ = try await session.execute("INSERT INTO dbo.Orders (name, total) VALUES (N'one', 1), (N'two', 2), (N'three', 3)", in: database)
            let dialect = SQLServerDialect(server: session.server)
            let details = Self.ordersDetails(database)
            let changes = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "2"]): ["name": "deux", "data": "0xCAFE",
                                                                                                            "created": "2024-05-08 12:35:29.123"]],
                                               inserts: [["name": "new", "total": "7.50"], ["id": "100", "name": "chosen"]],
                                               deletes: [RelationalRowChanges.RowKey(values: ["id": "3"])])
            let results = try await Self.save(try dialect.rowChangeStatements(changes, table: details, literals: false), session: session, database: database)
            // The update and the inserts return the rows as stored: computed values and generated keys included.
            let updated = try #require(results[1].first { $0.hasResultSet })
            #expect(updated.value("name", in: updated.rows[0]) == "deux" && updated.value("id", in: updated.rows[0]) == "2")
            let inserted = try #require(results[2].first { $0.hasResultSet })
            #expect(inserted.value("id", in: inserted.rows[0]) == "4" && inserted.value("doubled", in: inserted.rows[0])?.hasPrefix("15") == true)
            let chosen = try #require(results[3].first { $0.hasResultSet })
            #expect(chosen.value("id", in: chosen.rows[0]) == "100")
            let stored = try await session.query("""
                SELECT id, name, CONVERT(varchar(20), data, 1) AS data, CONVERT(varchar(23), created, 126) AS created FROM dbo.Orders ORDER BY id
                """, in: database)
            #expect(Self.ids(stored) == ["1", "2", "4", "100"])
            #expect(stored.value("data", in: stored.rows[1]) == "0xCAFE" && stored.value("created", in: stored.rows[1]) == "2024-05-08T12:35:29.123")
            // An identity insert that fails still turns IDENTITY_INSERT off, so another table on the same connection can have it.
            _ = try await session.execute("CREATE TABLE dbo.Other (id int IDENTITY PRIMARY KEY)", in: database)
            let duplicate = try dialect.rowChangeStatements(RelationalRowChanges(inserts: [["id": "100", "name": "again"]]), table: details, literals: false)
            let connection = try await session.openConnection(to: database)
            await #expect(throws: (any Error).self) { try await connection.execute(duplicate[0].sql, parameters: duplicate[0].parameters) }
            _ = try await connection.execute("SET IDENTITY_INSERT dbo.Other ON; SET IDENTITY_INSERT dbo.Other OFF;")
            await connection.close()
            // A row deleted in the meantime fails the save, and the transaction rolls back.
            let vanished = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "1"]): ["name": "uno"],
                                                          RelationalRowChanges.RowKey(values: ["id": "3"]): ["name": "gone"]])
            await #expect(throws: (any Error).self) {
                try await Self.save(try dialect.rowChangeStatements(vanished, table: details, literals: false), session: session, database: database)
            }
            #expect(try await session.query("SELECT name FROM dbo.Orders WHERE id = 1", in: database).rows.first?.first == "one")
        }
    }

    @Test("A table without a key is changed by its whole row, and rows exactly alike refuse rather than change together: catches an update of every duplicate")
    func rowChangesWithoutKey() async throws {
        try await SQLServerLive.withScratchDatabase("query_rows_nokey") { session, database in
            _ = try await session.execute("CREATE TABLE dbo.Log (code varchar(10), note nvarchar(40), amount decimal(10, 2), at datetime, body nvarchar(max))",
                                          in: database)
            _ = try await session.execute("""
                INSERT INTO dbo.Log VALUES ('A', N'first', 1.50, '2024-05-08T10:00:00', N'x'), ('B', NULL, 2, NULL, N'y'), ('C', N'twin', 3, NULL, NULL),
                    ('C', N'twin', 3, NULL, NULL);
                """, in: database)
            let dialect = SQLServerDialect(server: session.server)
            let columns = [
                RelationalColumnInfo(name: "code", position: 1, type: SQLServerQueryTypes.varchar),
                RelationalColumnInfo(name: "note", position: 2, type: SQLServerQueryTypes.nvarchar),
                RelationalColumnInfo(name: "amount", position: 3, type: SQLServerQueryTypes.decimal),
                RelationalColumnInfo(name: "at", position: 4, type: SQLServerQueryTypes.datetime),
                RelationalColumnInfo(name: "body", position: 5, type: SQLServerQueryTypes.nvarcharMax),
            ]
            let details = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "Log"), kind: .table), columns: columns)
            let first = RelationalRowChanges.RowKey(values: ["code": "A", "note": "first", "amount": "1.50", "at": "2024-05-08 10:00:00", "body": "x"])
            let second = RelationalRowChanges.RowKey(values: ["code": "B", "note": nil, "amount": "2.00", "at": nil, "body": "y"])
            let changes = RelationalRowChanges(updates: [first: ["note": "changed"]], deletes: [second])
            _ = try await Self.save(try dialect.rowChangeStatements(changes, table: details, literals: false), session: session, database: database)
            let rows = try await session.query("SELECT code, note FROM dbo.Log ORDER BY code, note", in: database)
            #expect(rows.rows.map { $0[0] ?? "" } == ["A", "C", "C"] && rows.rows[0][1] == "changed")
            // Two rows exactly alike: changing one would change both, so the save fails and nothing changes.
            let twin = RelationalRowChanges.RowKey(values: ["code": "C", "note": "twin", "amount": "3.00", "at": nil, "body": nil])
            await #expect(throws: (any Error).self) {
                try await Self.save(try dialect.rowChangeStatements(RelationalRowChanges(updates: [twin: ["note": "one"]]), table: details, literals: false),
                                    session: session, database: database)
            }
            #expect(try await session.query("SELECT COUNT(*) FROM dbo.Log WHERE note = N'twin'", in: database).rows.first?.first == "2")
        }
    }

    @Test("Dates save the same whatever language the connection speaks: catches a British connection saving 8 May as 5 August")
    func datesWhateverTheLanguage() async throws {
        try await SQLServerLive.withScratchDatabase("query_dates") { session, database in
            _ = try await session.execute(Self.createOrders, in: database)
            _ = try await session.execute("INSERT INTO dbo.Orders (name) VALUES (N'one')", in: database)
            let dialect = SQLServerDialect(server: session.server)
            let changes = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "1"]): ["created": "2024-05-08 00:00:00"]])
            for literals in [false, true] {
                _ = try await session.execute("UPDATE dbo.Orders SET created = NULL", in: database)
                let statements = try dialect.rowChangeStatements(changes, table: Self.ordersDetails(database), literals: literals)
                _ = try await Self.save(statements, session: session, database: database, before: ["SET LANGUAGE British"])
                let stored = try await session.query("SELECT CONVERT(char(10), created, 23) FROM dbo.Orders", in: database)
                #expect(stored.rows.first?.first == "2024-05-08", "literals: \(literals)")
            }
        }
    }

    @Test("XML pasted with an encoding declaration saves as SQL Server keeps it: catches an edit refused as unable to switch the encoding")
    func xmlWithDeclaration() async throws {
        try await SQLServerLive.withScratchDatabase("query_xml") { session, database in
            _ = try await session.execute("CREATE TABLE dbo.Docs (id int PRIMARY KEY, spec xml NULL)", in: database)
            _ = try await session.execute("INSERT INTO dbo.Docs (id) VALUES (1)", in: database)
            let columns = [RelationalColumnInfo(name: "id", position: 1, type: SQLServerQueryTypes.int, isNullable: false, isPrimaryKey: true),
                           RelationalColumnInfo(name: "spec", position: 2, type: SQLServerQueryTypes.xml)]
            let details = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "Docs"), kind: .table), columns: columns,
                                                 constraints: [RelationalConstraint(name: "PK_Docs", kind: .primaryKey, columns: ["id"])])
            let changes = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "1"]):
                                                            ["spec": "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<a>é</a>"]])
            let dialect = SQLServerDialect(server: session.server)
            _ = try await Self.save(try dialect.rowChangeStatements(changes, table: details, literals: false), session: session, database: database)
            let stored = try await session.query("SELECT CONVERT(nvarchar(max), spec) FROM dbo.Docs", in: database)
            #expect(stored.rows.first?.first == "<a>é</a>")
        }
    }

    @Test("A table with an enabled trigger saves without OUTPUT and reads the row back by its key or new identity: catches SQL Server refusing the save")
    func triggers() async throws {
        try await SQLServerLive.withScratchDatabase("query_triggers") { session, database in
            _ = try await session.execute(Self.createOrders, in: database)
            _ = try await session.execute("""
                CREATE TRIGGER dbo.trg_Orders ON dbo.Orders AFTER INSERT, UPDATE AS
                    UPDATE o SET name = UPPER(o.name) FROM dbo.Orders AS o JOIN inserted AS i ON i.id = o.id;
                """, in: database)
            let dialect = SQLServerDialect(server: session.server)
            let details = Self.ordersDetails(database, triggers: [RelationalTrigger(name: "trg_Orders", timing: "AFTER", events: ["INSERT", "UPDATE"])])
            let results = try await Self.save(try dialect.rowChangeStatements(RelationalRowChanges(inserts: [["name": "quiet"]]), table: details, literals: false),
                                              session: session, database: database)
            let read = try #require(results[0].first { $0.hasResultSet })
            #expect(read.value("name", in: read.rows[0]) == "QUIET" && read.value("id", in: read.rows[0]) == "1")
            let update = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "1"]): ["name": "loud"]])
            let updated = try await Self.save(try dialect.rowChangeStatements(update, table: details, literals: false), session: session, database: database)
            #expect(updated[0].first { $0.hasResultSet }.map { $0.value("name", in: $0.rows[0]) } == "LOUD")
        }
    }

    @Test("INSERT statements load rows exactly, a thousand at most to a statement: catches a VALUES list the server refuses")
    func inserts() async throws {
        try await SQLServerLive.withScratchDatabase("query_inserts") { session, database in
            _ = try await session.execute("CREATE TABLE dbo.Copy (id int, name nvarchar(40), amount decimal(10, 2), at datetime, data varbinary(8), rv rowversion)",
                                          in: database)
            let dialect = SQLServerDialect(server: session.server)
            let columns = [RelationalColumn(name: "id", type: SQLServerQueryTypes.int), RelationalColumn(name: "name", type: SQLServerQueryTypes.nvarchar),
                           RelationalColumn(name: "amount", type: SQLServerQueryTypes.decimal), RelationalColumn(name: "at", type: SQLServerQueryTypes.datetime),
                           RelationalColumn(name: "data", type: SQLServerQueryTypes.varbinary), RelationalColumn(name: "rv", type: SQLServerQueryTypes.rowversion)]
            var rows: [RelationalRow] = (1...1500).map { [String($0), "row \($0)", "1.25", "2024-05-08 12:00:00", "0x01", "0x00"] }
            rows.append(["0", "it's 😀", nil, nil, nil, nil])
            let statements = dialect.insertStatements(into: Self.object(database, "Copy"), columns: columns, rows: rows, rowsPerStatement: 5000)
            #expect(statements.count == 2)
            for statement in statements { _ = try await session.execute(statement, in: database) }
            let check = try await session.query("""
                SELECT COUNT(*) AS n, SUM(amount) AS total, MAX(CASE WHEN id = 0 THEN name END) AS odd,
                    MIN(CONVERT(char(10), at, 23)) AS day FROM dbo.Copy
                """, in: database)
            let row = try #require(check.rows.first)
            #expect(check.value("n", in: row) == "1501" && check.value("odd", in: row) == "it's 😀" && check.value("day", in: row) == "2024-05-08")
            #expect(check.value("total", in: row)?.hasPrefix("1875") == true)
        }
    }
}
