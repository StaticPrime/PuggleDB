import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s bulk load against real servers: values of every common type in and back out unchanged.
@Suite("Live: SQL Server bulk loads", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerBulkLoadLiveTests {
    /// Two rows of every common type (the second all NULL but its id), as the server writes them.
    private static let values = """
        SELECT * FROM (VALUES
            (CAST(7 AS int), CAST(-32768 AS smallint), CAST(-9223372036854775808 AS bigint), CAST(255 AS tinyint), CAST(1 AS bit),
             CAST(1234567890123456789012345678.0123456789 AS decimal(38,10)), CAST(-922337203685477.5808 AS money), CAST(1.0E-300 AS float),
             CAST(3.25 AS real), CAST('0001-01-01' AS date), CAST('9999-12-31 23:59:59.9999999' AS datetime2(7)), CAST('2024-02-29 13:14:15.997' AS datetime),
             CAST('23:59:59.1234567' AS time(7)), CAST('2024-03-01 10:00:00.1234567 -05:30' AS datetimeoffset(7)),
             CAST('6F9619FF-8B86-D011-B42D-00C04FC964FF' AS uniqueidentifier), N'Zoë 日本 😀', CAST('café' AS varchar(50)), REPLICATE(CAST(N'x' AS nvarchar(max)), 5000),
             0x00FF10, N'<a b="1">t</a>'),
            (CAST(8 AS int), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
        ) AS v(id, small, big, tiny, flag, exact, cash, approx, single, day, moment, old, clock, zoned, ref, name, latin, note, bytes, doc)
        """

    private static let table = """
        CREATE TABLE dbo.typed (
            id int IDENTITY(1,1) NOT NULL PRIMARY KEY, small smallint NULL, big bigint NULL, tiny tinyint NULL, flag bit NULL,
            exact decimal(38,10) NULL, cash money NULL, approx float NULL, single real NULL, day date NULL, moment datetime2(7) NULL,
            old datetime NULL, clock time(7) NULL, zoned datetimeoffset(7) NULL, ref uniqueidentifier NULL, name nvarchar(100) NULL,
            latin varchar(50) COLLATE Latin1_General_CI_AS NULL, note nvarchar(max) NULL, bytes varbinary(16) NULL, doc xml NULL)
        """

    private static let columns: [(String, String, RelationalValueCategory)] = [
        ("id", "int", .integer), ("small", "smallint", .integer), ("big", "bigint", .integer), ("tiny", "tinyint", .integer), ("flag", "bit", .boolean),
        ("exact", "decimal(38,10)", .decimal), ("cash", "money", .money), ("approx", "float", .floatingPoint), ("single", "real", .floatingPoint),
        ("day", "date", .date), ("moment", "datetime2(7)", .timestamp), ("old", "datetime", .timestamp), ("clock", "time(7)", .time),
        ("zoned", "datetimeoffset(7)", .timestampWithTimeZone), ("ref", "uniqueidentifier", .uuid), ("name", "nvarchar(100)", .text), ("latin", "varchar(50)", .text),
        ("note", "nvarchar(max)", .text), ("bytes", "varbinary(16)", .binary), ("doc", "xml", .xml),
    ]

    private static func infos() -> [RelationalColumnInfo] {
        columns.enumerated().map { index, column in
            RelationalColumnInfo(name: column.0, position: index + 1, type: RelationalColumnType(name: column.1, category: column.2), isNullable: index > 0,
                                 identity: index == 0 ? .always : .none, collation: column.0 == "latin" ? "Latin1_General_CI_AS" : nil)
        }
    }

    @Test("Every common type bulk-loads as the text the client reads it back as, NULL and identity values kept, and the identity goes on past them: catches a value changed on its way in")
    func types() async throws {
        try await SQLServerLive.withScratchDatabase("bulk_types") { session, database in
            _ = try await session.execute(Self.table, in: database)
            let source = try await session.query(Self.values, in: database)
            let target = RelationalObjectRef(database: database, schema: "dbo", name: "typed")
            let loaded = try await session.withConnection(to: database) { connection in
                try await SQLServerBulkLoader().load(RelationalRowChannel.stream(of: source.rows, batchSize: 1), into: target, columns: Self.infos(), on: connection)
            }
            #expect(loaded == 2)
            let list = "id, small, big, tiny, flag, exact, cash, approx, single, day, moment, old, clock, zoned, ref, name, latin, note, bytes, CAST(doc AS nvarchar(max)) AS doc"
            let difference = try await SQLServerTransferLive.difference("SELECT \(list) FROM dbo.typed", "SELECT \(list) FROM (\(Self.values)) AS s", in: database, session: session)
            #expect(difference == 0)
            _ = try await session.execute("INSERT INTO dbo.typed (small) VALUES (1)", in: database)
            #expect(try await SQLServerTransferLive.value("SELECT MAX(id) FROM dbo.typed", in: database, session: session) == "9")
        }
    }

    @Test("A load with a row the server refuses keeps none of its rows and says why: catches half a batch kept after a duplicate key")
    func refused() async throws {
        try await SQLServerLive.withScratchDatabase("bulk_refused") { session, database in
            _ = try await session.execute("CREATE TABLE dbo.keyed (id int NOT NULL PRIMARY KEY, name nvarchar(10) NULL)", in: database)
            let target = RelationalObjectRef(database: database, schema: "dbo", name: "keyed")
            let columns = [RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "int", category: .integer), isNullable: false),
                           RelationalColumnInfo(name: "name", position: 2, type: RelationalColumnType(name: "nvarchar(10)", category: .text))]
            await #expect(throws: (any Error).self) {
                try await session.withConnection(to: database) { connection in
                    try await SQLServerBulkLoader().load(RelationalRowChannel.stream(of: [["1", "a"], ["1", "b"]], batchSize: 1), into: target, columns: columns, on: connection)
                }
            }
            #expect(try await SQLServerTransferLive.value("SELECT COUNT(*) FROM dbo.keyed", in: database, session: session) == "0")
        }
    }
}

/// The shared transfers against real SQL Servers, over the real client and bulk load, with the test dialect’s plain
/// T-SQL: exports read back by imports, INSERT scripts restored, imports that widen, copies between databases, and
/// scripts with batches and errors.
@Suite("Live: SQL Server transfers", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerTransferLiveTests {
    private static let peopleDDL = """
        CREATE TABLE dbo.people (id int IDENTITY(1,1) NOT NULL PRIMARY KEY, name nvarchar(100) NULL, total decimal(12,2) NULL, born date NULL,
            stamp datetime2(3) NULL, ref uniqueidentifier NULL, flag bit NULL);
        SET IDENTITY_INSERT dbo.people ON;
        INSERT INTO dbo.people (id, name, total, born, stamp, ref, flag) VALUES
            (3, N'Zoë, "the" 日本', 12.50, '1990-02-28', '2024-03-01 10:00:00.123', '6F9619FF-8B86-D011-B42D-00C04FC964FF', 1),
            (9, N'Bob', -0.01, NULL, NULL, NULL, 0),
            (12, NULL, NULL, '2000-01-01', '1999-12-31 23:59:59.999', NEWID(), NULL);
        SET IDENTITY_INSERT dbo.people OFF;
        """

    private static func peopleDetails(_ database: String) -> RelationalTableDetails {
        func column(_ name: String, _ type: String, _ category: RelationalValueCategory, position: Int) -> RelationalColumnInfo {
            RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type, category: category), isNullable: position > 1,
                                 identity: position == 1 ? .always : .none, identitySeed: position == 1 ? "1" : nil, identityIncrement: position == 1 ? "1" : nil)
        }
        return RelationalTableDetails(
            object: RelationalObject(ref: RelationalObjectRef(database: database, schema: "dbo", name: "people"), kind: .table),
            columns: [column("id", "int", .integer, position: 1), column("name", "nvarchar(100)", .text, position: 2), column("total", "decimal(12,2)", .decimal, position: 3),
                      column("born", "date", .date, position: 4), column("stamp", "datetime2(3)", .timestamp, position: 5),
                      column("ref", "uniqueidentifier", .uuid, position: 6), column("flag", "bit", .boolean, position: 7)],
            constraints: [RelationalConstraint(name: "PK_people", kind: .primaryKey, columns: ["id"])]
        )
    }

    @Test("A table exported as CSV and JSON Lines and imported into new tables, by bulk load and by INSERTs, holds the same rows: catches values that don’t survive a round trip")
    func exportImportRoundTrip() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_roundtrip") { base, database in
            _ = try await base.execute(Self.peopleDDL, in: database)
            let dialect = SQLServerTransferLive.dialect()
            dialect.tables.add(Self.peopleDetails(database), rows: 3)
            let session = SwappedDialectSession(base, dialect: dialect)
            let people = RelationalObjectRef(database: database, schema: "dbo", name: "people")
            try await RelationalTransferTest.withFolder { folder in
                let csv = folder.appendingPathComponent("people.csv")
                let jsonl = folder.appendingPathComponent("people.jsonl")
                _ = try await RelationalExportJob(source: .object(people, nil), format: .csv(CSVExportOptions()), destination: .file(csv)).run(session: session)
                _ = try await RelationalExportJob(source: .object(people, nil), format: .json(lines: true, pretty: false), destination: .file(jsonl)).run(session: session)
                var fromCSV = RelationalImportJob(file: csv, format: .csv(delimiter: "", hasHeader: true, nullText: ""),
                                                  target: RelationalObjectRef(database: database, schema: "dbo", name: "people_csv"), createsTable: true)
                fromCSV.method = .bulkLoad
                let csvReport = try await fromCSV.run(session: session)
                let fromJSON = RelationalImportJob(file: jsonl, format: .json, target: RelationalObjectRef(database: database, schema: "dbo", name: "people_json"),
                                                   createsTable: true)
                let jsonReport = try await fromJSON.run(session: session)
                #expect(csvReport.documents == 3 && jsonReport.documents == 3 && csvReport.issues.isEmpty && jsonReport.issues.isEmpty)
            }
            let list = "id, name, total, born, stamp, ref, CAST(flag AS int) AS flag"
            #expect(try await SQLServerTransferLive.difference("SELECT \(list) FROM dbo.people", "SELECT \(list) FROM dbo.people_csv", in: database, session: base) == 0)
            #expect(try await SQLServerTransferLive.difference("SELECT \(list) FROM dbo.people", "SELECT \(list) FROM dbo.people_json", in: database, session: base) == 0)
        }
    }

    @Test("INSERT statements exported from a table restore it with its identity values through the script runner: catches an INSERT script that can’t run back")
    func insertScriptRestores() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_inserts") { base, database in
            _ = try await base.execute(Self.peopleDDL + "\nSELECT * INTO dbo.people_saved FROM dbo.people;", in: database)
            let dialect = SQLServerTransferLive.dialect()
            dialect.tables.add(Self.peopleDetails(database), rows: 3)
            let session = SwappedDialectSession(base, dialect: dialect)
            try await RelationalTransferTest.withFolder { folder in
                let file = folder.appendingPathComponent("people.sql")
                _ = try await RelationalExportJob(source: .object(RelationalObjectRef(database: database, schema: "dbo", name: "people"), nil),
                                                  format: .sqlInserts(table: nil, rowsPerStatement: 2), destination: .file(file)).run(session: session)
                _ = try await base.execute("DELETE FROM dbo.people", in: database)
                let report = try await RelationalScriptRunner(script: .file(file), database: database).run(session: session)
                #expect(report.failed == 0 && report.issues.isEmpty)
            }
            #expect(try await SQLServerTransferLive.difference("SELECT * FROM dbo.people", "SELECT * FROM dbo.people_saved", in: database, session: base) == 0)
        }
    }

    @Test("An import widens a guessed column on the server before the row that needs it, and reports a value an existing column can’t hold by its row: catches an import that fails late or loses rows")
    func importWidensAndReports() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_widen") { base, database in
            let session = SwappedDialectSession(base, dialect: SQLServerTransferLive.dialect())
            try await RelationalTransferTest.withFolder { folder in
                var text = "n,label\n"
                for number in 1...10_001 { text += "\(number),x\n" }
                text += "3.25," + String(repeating: "y", count: 60) + "\n"
                let file = try RelationalTransferTest.file("numbers.csv", text, in: folder)
                for method in [RelationalImportMethod.bulkLoad, .insert] {
                    let name = method == .bulkLoad ? "bulk" : "inserted"
                    var job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                                  target: RelationalObjectRef(database: database, schema: "dbo", name: name), createsTable: true, method: method)
                    job.batchSize = 4000
                    let report = try await job.run(session: session)
                    #expect(report.documents == 10_002 && report.failed == 0, "\(method)")
                    let types = try await base.query("""
                        SELECT c.name, TYPE_NAME(c.user_type_id), c.precision, c.scale, c.max_length FROM sys.columns AS c
                        WHERE c.object_id = OBJECT_ID(N'dbo.\(name)') ORDER BY c.column_id
                        """, in: database)
                    #expect(types.rows == [["n", "decimal", "7", "2", "5"], ["label", "nvarchar", "0", "0", "200"]], "\(method)")
                }
            }
            _ = try await base.execute("CREATE TABLE dbo.ints (n int NULL)", in: database)
            let dialect = SQLServerTransferLive.dialect()
            dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: database, schema: "dbo", name: "ints"), kind: .table),
                                                      columns: [RelationalColumnInfo(name: "n", position: 1, type: RelationalColumnType(name: "int", category: .integer))]))
            try await RelationalTransferTest.withFolder { folder in
                let file = try RelationalTransferTest.file("ints.csv", "n\n1\nx\n3\n", in: folder)
                let report = try await RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                                           target: RelationalObjectRef(database: database, schema: "dbo", name: "ints"))
                    .run(session: SwappedDialectSession(base, dialect: dialect))
                #expect(report.documents == 2 && report.issues.map(\.location) == ["row 3"])
            }
        }
    }

    @Test("Tables copied into another database by bulk load keep their rows, identity values, keys, defaults, checks, indexes and foreign keys: catches a copy that isn’t the table")
    func copyBetweenDatabases() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_copy_source") { source, sourceDatabase in
            try await SQLServerLive.withScratchDatabase("xfer_copy_target") { target, targetDatabase in
                _ = try await source.execute("""
                    CREATE TABLE dbo.customers (id int NOT NULL CONSTRAINT PK_customers PRIMARY KEY, name nvarchar(100) NULL);
                    CREATE TABLE dbo.orders (id int IDENTITY(1,1) NOT NULL CONSTRAINT PK_orders PRIMARY KEY,
                        customer_id int NULL CONSTRAINT FK_orders_customers REFERENCES dbo.customers (id),
                        total decimal(10,2) NULL CONSTRAINT DF_orders_total DEFAULT ((0)) CONSTRAINT CK_orders_total CHECK (total >= 0),
                        doubled AS (total * 2));
                    CREATE INDEX IX_orders_customer ON dbo.orders (customer_id);
                    INSERT INTO dbo.customers VALUES (1, N'Ann'), (2, N'Bob');
                    SET IDENTITY_INSERT dbo.orders ON;
                    INSERT INTO dbo.orders (id, customer_id, total) VALUES (5, 1, 12.50), (9, 2, 0.10);
                    SET IDENTITY_INSERT dbo.orders OFF;
                    """, in: sourceDatabase)
                let sourceDialect = SQLServerTransferLive.dialect()
                let orders = RelationalObjectRef(database: sourceDatabase, schema: "dbo", name: "orders")
                let customers = RelationalObjectRef(database: sourceDatabase, schema: "dbo", name: "customers")
                var ordersDetails = RelationalTransferTest.ordersTable(orders, customers: customers)
                ordersDetails.columns[2].defaultConstraintName = "DF_orders_total"
                ordersDetails.constraints[2].definition = "([total]>=(0))"
                sourceDialect.tables.add(ordersDetails, rows: 2)
                sourceDialect.tables.add(RelationalTransferTest.customersTable(customers), rows: 2)
                let copy = RelationalTableCopy(sources: [orders, customers], targetDatabase: targetDatabase, targetSchema: "dbo")
                let report = try await copy.run(from: SwappedDialectSession(source, dialect: sourceDialect), to: SwappedDialectSession(target, dialect: SQLServerTransferLive.dialect()))
                #expect(report.documents == 4 && report.issues.isEmpty)
                let list = "SELECT id, customer_id, total, doubled FROM [\(sourceDatabase)].dbo.orders"
                #expect(try await SQLServerTransferLive.difference(list, "SELECT id, customer_id, total, doubled FROM dbo.orders", in: targetDatabase, session: target) == 0)
                let objects = try await target.query("""
                    SELECT name FROM sys.objects WHERE type IN ('PK', 'F', 'D', 'C') UNION ALL SELECT name FROM sys.indexes WHERE name = N'IX_orders_customer' ORDER BY name
                    """, in: targetDatabase)
                #expect(objects.rows.map { $0.first ?? nil } == ["CK_orders_total", "DF_orders_total", "FK_orders_customers", "IX_orders_customer", "PK_customers", "PK_orders"])
                _ = try await target.execute("INSERT INTO dbo.orders (customer_id) VALUES (1)", in: targetDatabase)
                #expect(try await SQLServerTransferLive.value("SELECT MAX(id) FROM dbo.orders", in: targetDatabase, session: target) == "10")
            }
        }
    }

    @Test("A script runs its GO batches with repeats, reports an error at the script’s line, and rolls everything back in one transaction: catches a restore that half happens")
    func scripts() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_scripts") { base, database in
            let session = SwappedDialectSession(base, dialect: SQLServerTransferLive.dialect())
            let script = "CREATE TABLE dbo.counts (n int NULL)\nGO\nINSERT INTO dbo.counts VALUES (1)\nGO 3\nPRINT 'halfway'\nSELECT 1\nSELECT * FROM dbo.nowhere\nGO\n"
            let batches = LockedValue<[RelationalScriptRunner.BatchResult]>([])
            let report = try await RelationalScriptRunner(script: .text(script), database: database, options: .init(stopsOnError: false))
                .run(session: session, batch: { result in batches.withLock { $0.append(result) } })
            #expect(report.documents == 4 && report.issues.first?.location == "line 7")
            #expect(batches.value.last?.messages.contains { $0.message == "halfway" } == true)
            #expect(try await SQLServerTransferLive.value("SELECT COUNT(*) FROM dbo.counts", in: database, session: base) == "3")
            let failing = "INSERT INTO dbo.counts VALUES (2)\nGO\nINSERT INTO dbo.counts VALUES ('x')\nGO\n"
            let rolledBack = try await RelationalScriptRunner(script: .text(failing), database: database, options: .init(singleTransaction: true)).run(session: session)
            #expect(rolledBack.failed == 1)
            #expect(try await SQLServerTransferLive.value("SELECT COUNT(*) FROM dbo.counts", in: database, session: base) == "3")
        }
    }
}

/// The transfers with SQL Server’s own dialect, catalog and Generate Scripts: a database dumped and restored elsewhere,
/// and tables copied as the catalog describes them.
@Suite("Live: SQL Server transfers with SQL Server’s dialect", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerDialectTransferLiveTests {
    @Test("A dumped database restores into another with its schemas, tables, rows, view and procedure: catches a dump that can’t stand in for a backup")
    func dumpAndRestore() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_dump_source") { source, sourceDatabase in
            _ = try await source.execute("CREATE SCHEMA sales", in: sourceDatabase)
            _ = try await source.execute("""
                CREATE TABLE sales.customers (id int IDENTITY(1,1) NOT NULL PRIMARY KEY, name nvarchar(100) NOT NULL);
                CREATE TABLE sales.orders (id int NOT NULL PRIMARY KEY, customer_id int NOT NULL REFERENCES sales.customers (id), total decimal(10,2) NOT NULL);
                INSERT INTO sales.customers (name) VALUES (N'Ann'), (N'Zoë');
                INSERT INTO sales.orders VALUES (1, 1, 12.50), (2, 2, 7.00);
                """, in: sourceDatabase)
            _ = try await source.execute("CREATE VIEW sales.totals AS SELECT customer_id, SUM(total) AS total FROM sales.orders GROUP BY customer_id", in: sourceDatabase)
            _ = try await source.execute("CREATE PROCEDURE sales.report AS SELECT * FROM sales.totals", in: sourceDatabase)
            try await RelationalTransferTest.withFolder { folder in
                let file = folder.appendingPathComponent("dump.sql")
                let dump = try await RelationalDumpJob(scope: .database(sourceDatabase), file: file).run(session: source)
                #expect(dump.output == file)
                try await SQLServerLive.withScratchDatabase("xfer_dump_target") { target, targetDatabase in
                    let restore = try await RelationalScriptRunner(script: .file(file), database: targetDatabase).run(session: target)
                    #expect(restore.failed == 0, "\(restore.issues)")
                    #expect(try await SQLServerTransferLive.value("SELECT COUNT(*) FROM sales.orders", in: targetDatabase, session: target) == "2")
                    #expect(try await SQLServerTransferLive.value("SELECT OBJECT_ID(N'sales.report')", in: targetDatabase, session: target) != nil)
                    #expect(try await SQLServerTransferLive.difference("SELECT * FROM [\(sourceDatabase)].sales.totals", "SELECT * FROM sales.totals",
                                                                       in: targetDatabase, session: target) == 0)
                }
            }
        }
    }

    @Test("Tables copied with SQL Server’s catalog and DDL hold the same rows in the other database: catches a copy that only works with hand-made definitions")
    func copyWithTheCatalog() async throws {
        try await SQLServerLive.withScratchDatabase("xfer_dialect_source") { source, sourceDatabase in
            try await SQLServerLive.withScratchDatabase("xfer_dialect_target") { target, targetDatabase in
                _ = try await source.execute("""
                    CREATE TABLE dbo.items (id int IDENTITY(10,5) NOT NULL PRIMARY KEY, name nvarchar(40) NOT NULL UNIQUE, price money NULL, added datetime2(0) NULL DEFAULT SYSDATETIME());
                    INSERT INTO dbo.items (name, price) VALUES (N'a', 1.5), (N'b', NULL);
                    """, in: sourceDatabase)
                let copy = RelationalTableCopy(sources: [RelationalObjectRef(database: sourceDatabase, schema: "dbo", name: "items")], targetDatabase: targetDatabase,
                                               targetSchema: "dbo")
                let report = try await copy.run(from: source, to: target)
                #expect(report.documents == 2 && report.issues.isEmpty, "\(report.issues)")
                #expect(try await SQLServerTransferLive.difference("SELECT * FROM [\(sourceDatabase)].dbo.items", "SELECT * FROM dbo.items", in: targetDatabase, session: target) == 0)
            }
        }
    }
}
