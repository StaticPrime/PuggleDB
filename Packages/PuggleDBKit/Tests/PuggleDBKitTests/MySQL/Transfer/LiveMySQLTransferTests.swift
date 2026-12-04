import Foundation
import Testing
@testable import PuggleDBKit

/// The database the live transfer suites dump, restore and copy: every common type with awkward values, a generated and
/// an invisible column, a foreign key and a check, an AUTO_INCREMENT row numbered 0, zero dates, views on views, a
/// procedure whose body holds semicolons, an event, and (where the server lets the master user make them) a function
/// and two triggers in a set order.
enum LiveTransferFixture {
    static let tables = [
        "CREATE TABLE customers (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, name VARCHAR(60) NULL, region CHAR(2) CHARACTER SET latin1 NULL)",
        """
        CREATE TABLE orders (
          id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, customer_id INT NULL, total DECIMAL(30,10) NOT NULL DEFAULT 0, ratio FLOAT NULL,
          precise DOUBLE NULL, big BIGINT UNSIGNED NULL, flags BIT(10) NULL, photo BLOB NULL, code BINARY(4) NULL, placed DATETIME(6) NULL,
          stamped TIMESTAMP(3) NULL, day DATE NULL, span TIME(6) NULL, yr YEAR NULL, kind ENUM('small','large') NULL, tags SET('a','b','c') NULL,
          doc JSON NULL, place POINT SRID 4326 NULL, shape GEOMETRY NULL, note TEXT NULL, doubled DECIMAL(31,10) AS (total * 2) VIRTUAL,
          secret VARCHAR(10) NULL INVISIBLE,
          KEY customer_id (customer_id),
          CONSTRAINT orders_customer FOREIGN KEY (customer_id) REFERENCES customers (id),
          CONSTRAINT orders_total CHECK (total >= 0)
        )
        """,
        "CREATE TABLE legacy (id INT PRIMARY KEY, d DATE NULL, dt DATETIME NULL)",
    ]

    static let customers = #"INSERT INTO customers (id, name, region) VALUES (0, 'Zero', 'NL'), (1, 'O''Brien\\Sons\nLtd\ttab', 'FR'), (2, 'héllo 🐶', NULL)"#

    static let orders = #"""
        INSERT INTO orders (id, customer_id, total, ratio, precise, big, flags, photo, code, placed, stamped, day, span, yr, kind, tags, doc, place,
          shape, note, secret) VALUES
          (1, 0, 12345678901234567890.0123456789, 1.2345678, 0.1, 18446744073709551615, b'1010101010', 0x00FF0A5C270D, 0x01020304,
           '2026-12-01 10:20:30.123456', '2026-12-01 10:20:30.125', '2026-12-01', '-837:12:34.000001', 2026, 'large', 'a,c',
           '{"a": [1, 2.5], "b": null, "c": "x\\"y"}', ST_GeomFromText('POINT(52.37 4.89)', 4326), ST_GeomFromText('POLYGON((0 0,0 1,1 1,0 0))'),
           'line1\nline2 \\ end', 's1'),
          (2, 1, 0, -0.5, -1e-300, 0, b'0', '', 0x00000000, NULL, NULL, NULL, NULL, 0, 'small', '', '[]', NULL, NULL, '', NULL),
          (3, NULL, 99.5, 3.4e38, 1.7976931348623157e308, NULL, NULL, NULL, NULL, '1000-01-01 00:00:00', '1970-01-01 00:00:01', '9999-12-31',
           '838:59:59', 2155, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
        """#

    static let legacy = "INSERT INTO legacy VALUES (1, '0000-00-00', '0000-00-00 00:00:00'), (2, '2026-02-28', NULL)"

    static let views = [
        "CREATE VIEW z_base AS SELECT id, total FROM orders WHERE total > 0",
        "CREATE VIEW a_summary AS SELECT COUNT(*) AS n, SUM(total) AS s FROM z_base",
    ]

    static let procedure = """
        CREATE PROCEDURE archive_orders(IN cutoff DECIMAL(30,10))
        BEGIN
          DELETE FROM orders WHERE total < cutoff;
          SELECT 'done; really' AS outcome;
        END
        """

    static let function = "CREATE FUNCTION doubled_total(n DECIMAL(30,10)) RETURNS DECIMAL(31,10) DETERMINISTIC RETURN n * 2"

    static let triggers = [
        "CREATE TRIGGER orders_bi BEFORE INSERT ON orders FOR EACH ROW SET NEW.note = CONCAT(IFNULL(NEW.note, ''), 'a')",
        "CREATE TRIGGER orders_bi2 BEFORE INSERT ON orders FOR EACH ROW FOLLOWS orders_bi BEGIN SET NEW.note = CONCAT(NEW.note, 'b'); END",
    ]

    static let event = "CREATE EVENT nightly ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 03:00:00' ON COMPLETION PRESERVE DISABLE DO DELETE FROM orders WHERE total < 0"

    /// Makes the database’s objects and rows in `database`; returns how many objects a dump of it writes.
    static func make(in database: String, session: any MySQLSession) async throws -> Int {
        try await LiveMySQLTransfer.run(tables, in: database, session: session)
        try await LiveMySQLTransfer.run([customers], in: database, sqlMode: "NO_AUTO_VALUE_ON_ZERO", session: session)
        try await LiveMySQLTransfer.run([orders], in: database, session: session)
        try await LiveMySQLTransfer.run([legacy], in: database, sqlMode: "", session: session)
        try await LiveMySQLTransfer.run(views + [procedure, event], in: database, session: session)
        var objects = tables.count + views.count + 2
        if try await LiveMySQLTransfer.makes(function, in: database, session: session) { objects += 1 }
        for trigger in triggers where try await LiveMySQLTransfer.makes(trigger, in: database, session: session) { objects += 1 }
        return objects
    }

    /// What a database holds besides rows, as the server describes it (definers left out, which follow who restored it).
    static func definitions(of database: String, session: any MySQLSession) async throws -> [String] {
        try await LiveMySQLTransfer.definitions(of: database, session: session)
    }

    /// Values the server computes from rows, compared too: the generated column, the views, the spatial values as text.
    static func computed(of database: String, session: any MySQLSession) async throws -> [RelationalRow] {
        try await LiveMySQLTransfer.query("SELECT id, CAST(doubled AS CHAR), ST_AsText(place), ST_SRID(place), ST_AsText(shape) FROM orders ORDER BY id", in: database,
                                          session: session)
            + LiveMySQLTransfer.query("SELECT CAST(n AS CHAR), CAST(s AS CHAR) FROM a_summary", in: database, session: session)
    }

    /// Dumps `from` with the catalog’s scripting (through the shared dump job when `shared`) and restores the dump into
    /// `into` through Run SQL File, checking the restore ran whole and that both databases hold the same rows,
    /// definitions and computed values.
    static func roundTrip(on server: MySQLLive.Server, shared: Bool) async throws {
        try await MySQLLive.withScratchDatabase("transfer_dump_from", on: server) { source, from in
            let objects = try await make(in: from, session: source)
            try await MySQLLive.withScratchDatabase("transfer_dump_into", on: server) { target, into in
                try await RelationalTransferTest.withFolder { folder in
                    let file = folder.appendingPathComponent("dump.sql")
                    let report = shared
                        ? try await RelationalDumpJob(scope: .database(from), file: file).run(session: source)
                        : try await MySQLDatabaseDump(scope: .database(from), options: MySQLDatabaseDumpOptions(dropsExisting: true), file: file).run(session: source)
                    #expect(report.documents == objects && !report.wasStopped)
                    #expect(report.parts.map(\.documents) == [3, 2, 3])
                    let outcome = try await MySQLScriptRestore(script: .file(file), database: into).run(session: target)
                    #expect(outcome.failed == 0, "\(outcome.summary)")
                    #expect(try await LiveMySQLTransfer.rows(of: into, session: target) == LiveMySQLTransfer.rows(of: from, session: source))
                    #expect(try await definitions(of: into, session: target) == definitions(of: from, session: source))
                    #expect(try await computed(of: into, session: target) == computed(of: from, session: source))
                }
            }
        }
    }

    /// Restores the repository’s sample into a database of its own through Run SQL File, checks it holds what the live
    /// run’s own load of it holds, then dumps it with the catalog’s scripting and restores that into another database,
    /// checking the two are the same.
    static func sample(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("transfer_sample", on: server) { session, database in
            let script = try LiveMySQLTransfer.sampleScript(into: database)
            let statements = try session.dialect.batches(in: script).count
            let restored = try await MySQLScriptRestore(script: .text(script), database: database).run(session: session)
            #expect(restored.failed == 0 && restored.applied == statements, "\(restored.summary)")
            let counts = try await LiveMySQLTransfer.query("SELECT (SELECT COUNT(*) FROM categories), (SELECT COUNT(*) FROM customers), (SELECT COUNT(*) FROM products), "
                                                           + "(SELECT COUNT(*) FROM orders), (SELECT COUNT(*) FROM order_items), (SELECT COUNT(*) FROM reviews)",
                                                           in: database, session: session)
            #expect(counts == [["10", "40", "25", "120", "300", "40"]])
            let objects = try await LiveMySQLTransfer.query("SELECT (SELECT COUNT(*) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = DATABASE()), "
                                                            + "(SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE()), "
                                                            + "(SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE()), "
                                                            + "(SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE())", in: database, session: session)
            #expect(objects == [["2", "3", "1", "1"]])
            if try await LiveMySQLTransfer.exists("pugshop", session: session) {
                #expect(try await LiveMySQLTransfer.rows(of: database, session: session) == LiveMySQLTransfer.rows(of: "pugshop", session: session))
            }
            try await MySQLLive.withScratchDatabase("transfer_sample_copy", on: server) { target, copy in
                try await RelationalTransferTest.withFolder { folder in
                    let file = folder.appendingPathComponent("sample.sql")
                    let report = try await MySQLDatabaseDump(scope: .database(database), file: file).run(session: session)
                    #expect(report.documents == 13)
                    let outcome = try await MySQLScriptRestore(script: .file(file), database: copy).run(session: target)
                    #expect(outcome.failed == 0, "\(outcome.summary)")
                    #expect(try await LiveMySQLTransfer.rows(of: copy, session: target) == LiveMySQLTransfer.rows(of: database, session: session))
                    #expect(try await LiveMySQLTransfer.definitions(of: copy, session: target) == LiveMySQLTransfer.definitions(of: database, session: session))
                }
            }
        }
    }

    /// A table of the types an export and an import carry, with awkward values.
    static let typed = """
        CREATE TABLE typed (id INT NOT NULL PRIMARY KEY, label VARCHAR(40) NULL, amount DECIMAL(30,10) NULL, big BIGINT UNSIGNED NULL, ratio FLOAT NULL,
          flags BIT(10) NULL, bytes VARBINARY(10) NULL, day DATE NULL, at DATETIME(6) NULL, span TIME NULL, yr YEAR NULL, kind ENUM('small','large') NULL,
          doc JSON NULL, ok TINYINT(1) NULL)
        """
    static let typedRows = #"""
        INSERT INTO typed VALUES (1, 'a,b "quoted"\nline', 12345678901234567890.0123456789, 18446744073709551615, 1.5, b'1010101010', 0x00FF2C0A, '2026-12-01',
          '2026-12-01 10:20:30.123456', '-12:34:56', 2026, 'large', '{"a": [1, 2.5], "s": "x,y"}', 1),
          (2, '', 0, 0, -0.25, b'0', '', NULL, NULL, '838:59:59', 0, 'small', '[]', 0),
          (3, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
        """#

    /// Exports a table as CSV, JSON and INSERT statements, and reads each back into a copy of the table (CSV and JSON
    /// through the import with the bulk load, INSERTs through Run SQL File), checking every copy holds the same rows.
    static func exportImport(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("transfer_export", on: server) { session, database in
            try await LiveMySQLTransfer.run([typed, typedRows] + ["typed_csv", "typed_json", "typed_sql"].map { "CREATE TABLE \($0) LIKE typed" }, in: database,
                                            session: session)
            let source = RelationalObjectRef(database: database, schema: "", name: "typed")
            try await RelationalTransferTest.withFolder { folder in
                let csv = folder.appendingPathComponent("typed.csv")
                let json = folder.appendingPathComponent("typed.json")
                let sql = folder.appendingPathComponent("typed.sql")
                for (format, file) in [(RelationalExportFormat.csv(CSVExportOptions()), csv), (.json(lines: false, pretty: true), json),
                                       (.sqlInserts(table: RelationalObjectRef(database: "", schema: "", name: "typed_sql"), rowsPerStatement: 2), sql)] {
                    let report = try await RelationalExportJob(source: .object(source, nil), format: format, destination: .file(file)).run(session: session)
                    #expect(report.documents == 3)
                }
                for (format, file, table) in [(RelationalImportFormat.csv(delimiter: ",", hasHeader: true, nullText: ""), csv, "typed_csv"), (.json, json, "typed_json")] {
                    let target = RelationalObjectRef(database: database, schema: "", name: table)
                    let report = try await RelationalImportJob(file: file, format: format, target: target, method: .bulkLoad).run(session: session)
                    #expect(report.documents == 3 && report.failed == 0, "\(table): \(report.issues)")
                }
                let restored = try await MySQLScriptRestore(script: .file(sql), database: database).run(session: session)
                #expect(restored.failed == 0, "\(restored.summary)")
            }
            let rows = try await LiveMySQLTransfer.rows(of: database, session: session)
            for copy in ["typed_csv", "typed_json", "typed_sql"] { #expect(rows[copy] == rows["typed"], "\(copy)") }
        }
    }
}

/// MySQL’s transfers against every live server the run started: LOAD DATA with every awkward value and its warnings
/// where `local_infile` is on (the Aurora-like 8.0), INSERTs in its place where it’s off (Aurora-like 8.4, every fresh
/// install), INSERTs under the packet limit, spatial values through their own bytes, a dump restored into another
/// database and compared exactly, a table copy, and the identity that tells two tables apart.
@Suite("Live: MySQL transfer", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLTransferTests {
    static let loadColumns = [
        MySQLTransferTest.column("id", "int", .integer, identity: true), MySQLTransferTest.column("txt", "text", .text, position: 2),
        MySQLTransferTest.column("bin", "varbinary(10)", .binary, position: 3), MySQLTransferTest.column("bits", "bit(10)", .bitString, position: 4),
        MySQLTransferTest.column("flag", "tinyint(1)", .integer, position: 5), MySQLTransferTest.column("amount", "decimal(30,10)", .decimal, position: 6),
        MySQLTransferTest.column("at", "datetime(6)", .timestamp, position: 7), MySQLTransferTest.column("doc", "json", .json, position: 8),
    ]
    static let loadTable = "CREATE TABLE loaded (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, txt TEXT NULL, bin VARBINARY(10) NULL, bits BIT(10) NULL, "
        + "flag TINYINT(1) NULL, amount DECIMAL(30,10) NULL, at DATETIME(6) NULL, doc JSON NULL)"
    static let loadRows: [RelationalRow] = [
        ["0", "tab\there\nline\\back \\N NULL ' \"", "0x00FF0A5C", "1010101010", "1", "12345678901234567890.0123456789", "2026-12-01 10:20:30.123456", #"{"a": "x\"y"}"#],
        ["5", "", "0x", "0", "0", "0.0000000000", nil, "[]"],
        ["6", nil, nil, nil, nil, "-1.5000000000", nil, nil],
    ]
    static let readBack = "SELECT CAST(id AS CHAR), txt, CONCAT('0x', HEX(bin)), BIN(CAST(bits AS UNSIGNED)), CAST(flag AS CHAR), CAST(amount AS CHAR), "
        + "CAST(at AS CHAR), CAST(doc AS CHAR) FROM loaded ORDER BY id"

    /// Whether the server takes local files: LOAD DATA runs only there.
    static func takesLocalFiles(_ server: MySQLLive.Server) async throws -> Bool {
        try await MySQLLive.facts(of: server).localInfile
    }

    @Test("LOAD DATA LOCAL INFILE loads every awkward value exactly, an AUTO_INCREMENT 0 kept as 0 (where local_infile is on): catches the file’s escapes or terminators misread by the server",
          arguments: MySQLLive.Server.allCases)
    func loadsEveryValue(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await Self.takesLocalFiles(server) else { return }
        try await Self.loadsEveryValue(on: server)
    }

    /// The check, which `LiveMySQLLocalFilesTests` runs too, on a fresh install with `local_infile` turned on.
    static func loadsEveryValue(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("transfer_load", on: server) { session, database in
            _ = try await session.execute(Self.loadTable, in: database)
            let connection = try await session.openConnection(database: database)
            let result = try await MySQLBulkLoader(dialect: MySQLDialect(server: session.server), options: MySQLBulkLoader.Options(method: .loadData))
                .run(MySQLTransferTest.stream(Self.loadRows), into: RelationalObjectRef(database: database, schema: "", name: "loaded"), columns: Self.loadColumns, on: connection)
            await connection.close()
            #expect(result.rows == 3 && result.method == .loadData)
            let rows = try await LiveMySQLTransfer.query(Self.readBack, in: database, session: session)
            #expect(rows == [["0", "tab\there\nline\\back \\N NULL ' \"", "0x00FF0A5C", "1010101010", "1", "12345678901234567890.0123456789", "2026-12-01 10:20:30.123456",
                              #"{"a": "x\"y"}"#],
                             ["5", "", "0x", "0", "0", "0.0000000000", nil, "[]"], ["6", nil, nil, nil, nil, "-1.5000000000", nil, nil]])
        }
    }

    @Test("A duplicate key or a bad value, which LOAD DATA LOCAL turns into warnings, undoes the load and fails it with the server’s words; a note doesn’t (where local_infile is on): catches rows dropped or changed without a word",
          arguments: MySQLLive.Server.allCases)
    func loadWarnings(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await Self.takesLocalFiles(server) else { return }
        try await Self.loadWarnings(on: server)
    }

    /// The check, which `LiveMySQLLocalFilesTests` runs too, on a fresh install with `local_infile` turned on.
    static func loadWarnings(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("transfer_warnings", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE w (id INT PRIMARY KEY, n INT NULL, d DECIMAL(10,2) NULL)", in: database)
            let table = RelationalObjectRef(database: database, schema: "", name: "w")
            let columns = [MySQLTransferTest.column("id", "int", .integer), MySQLTransferTest.column("n", "int", .integer, position: 2),
                           MySQLTransferTest.column("d", "decimal(10,2)", .decimal, position: 3)]
            let loader = MySQLBulkLoader(dialect: MySQLDialect(server: session.server), options: MySQLBulkLoader.Options(method: .loadData))
            let connection = try await session.openConnection(database: database)
            _ = try await loader.run(MySQLTransferTest.stream([["1", "10", "1.00"]]), into: table, columns: columns, on: connection)
            let duplicate = await #expect(throws: MySQLBulkLoadError.self) {
                _ = try await loader.run(MySQLTransferTest.stream([["2", "20", nil], ["1", "30", nil]]), into: table, columns: columns, on: connection)
            }
            #expect(duplicate?.messages.first?.number == 1062 && duplicate?.errorDescription?.contains("Duplicate entry '1'") == true)
            let bad = await #expect(throws: MySQLBulkLoadError.self) {
                _ = try await loader.run(MySQLTransferTest.stream([["3", "abc", nil]]), into: table, columns: columns, on: connection)
            }
            #expect(bad?.messages.first?.number == 1366)
            let noted = try await loader.run(MySQLTransferTest.stream([["4", "40", "1.005"]]), into: table, columns: columns, on: connection)
            #expect(noted.rows == 1 && noted.notes.first?.number == 1265)
            await connection.close()
            #expect(try await LiveMySQLTransfer.query("SELECT id, n, CAST(d AS CHAR) FROM w ORDER BY id", in: database, session: session) == [["1", "10", "1.00"], ["4", "40", "1.01"]])
        }
    }

    @Test("INSERT statements stay under the size asked for and every row goes in, through MySQL’s own INSERT writer: catches rows lost between statements",
          arguments: MySQLLive.Server.allCases)
    func insertsInPieces(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_inserts", on: server) { session, database in
            _ = try await session.execute(Self.loadTable, in: database)
            let rows: [RelationalRow] = (1...60).map { [String($0), String(repeating: "é", count: 90), "0x0A", "1", "1", "1.5", nil, "{}"] }
            let connection = try await session.openConnection(database: database)
            let result = try await MySQLBulkLoader(dialect: MySQLDialect(server: session.server), options: MySQLBulkLoader.Options(method: .inserts, maxStatementBytes: 4000))
                .run(MySQLTransferTest.stream(rows, batchSize: 7), into: RelationalObjectRef(database: database, schema: "", name: "loaded"), columns: Self.loadColumns, on: connection)
            await connection.close()
            #expect(result.rows == 60 && result.method == .inserts)
            #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*), SUM(CHAR_LENGTH(txt)) FROM loaded", in: database, session: session) == [["60", "5400"]])
        }
    }

    @Test("Spatial values copied as their own bytes, through the bulk load (LOAD DATA where local_infile is on, INSERTs elsewhere) and as a dump’s 0x literal, come back as the same shapes in the same axis order: catches latitude and longitude swapped",
          arguments: MySQLLive.Server.allCases)
    func spatialBytes(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await Self.spatialBytes(on: server, method: try await Self.takesLocalFiles(server) ? .loadData : .inserts)
    }

    /// The check, which `LiveMySQLLocalFilesTests` runs too, on a fresh install with `local_infile` turned on.
    static func spatialBytes(on server: MySQLLive.Server, method: MySQLBulkLoader.Method) async throws {
        try await MySQLLive.withScratchDatabase("transfer_spatial", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE s (id INT PRIMARY KEY, p POINT SRID 4326 NULL, g GEOMETRY NULL)",
                                             "CREATE TABLE t LIKE s", "CREATE TABLE u LIKE s",
                                             "INSERT INTO s VALUES (1, ST_GeomFromText('POINT(52.37 4.89)', 4326), ST_GeomFromText('POLYGON((0 0,0 1,1 1,0 0))'))"],
                                            in: database, session: session)
            let bytes = try await LiveMySQLTransfer.query("SELECT CONCAT('0x', HEX(p)), CONCAT('0x', HEX(g)) FROM s", in: database, session: session)
            let columns = [MySQLTransferTest.column("id", "int", .integer), MySQLTransferTest.column("p", "point", .binary, position: 2),
                           MySQLTransferTest.column("g", "geometry", .binary, position: 3)]
            let connection = try await session.openConnection(database: database)
            let loaded = try await MySQLBulkLoader(dialect: MySQLDialect(server: session.server), options: MySQLBulkLoader.Options(method: method))
                .run(MySQLTransferTest.stream([["1"] + bytes[0]]), into: RelationalObjectRef(database: database, schema: "", name: "t"), columns: columns, on: connection)
            #expect(loaded.method == method)
            await connection.close()
            try await LiveMySQLTransfer.run(["INSERT INTO u VALUES (1, \(bytes[0][0] ?? "NULL"), \(bytes[0][1] ?? "NULL"))"], in: database, session: session)
            let shapes = "SELECT ST_AsText(p), ST_SRID(p), ST_Latitude(p), ST_AsText(g) FROM "
            let original = try await LiveMySQLTransfer.query(shapes + "s", in: database, session: session)
            #expect(original == [["POINT(52.37 4.89)", "4326", "52.37", "POLYGON((0 0,0 1,1 1,0 0))"]])
            #expect(try await LiveMySQLTransfer.query(shapes + "t", in: database, session: session) == original)
            #expect(try await LiveMySQLTransfer.query(shapes + "u", in: database, session: session) == original)
        }
    }

    @Test("A dump of a database restores into another with the same rows, definitions, routines, triggers in their order, events and computed values, through MySQL’s dump or the shared dump job: catches anything a dump loses or changes",
          arguments: MySQLLive.Server.allCases)
    func dumpRestoresExactly(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        // Each pair of servers a run starts goes through both: MySQL’s own dump on one, the shared job on the other.
        try await LiveTransferFixture.roundTrip(on: server, shared: [.mysql84, .community84, .community2610].contains(server))
    }

    @Test("The repository’s sample restores through Run SQL File as the live run’s own load of it does, and its dump restores into another database exactly: catches a real script or dump that doesn’t load",
          arguments: MySQLLive.Server.allCases)
    func sample(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await LiveTransferFixture.sample(on: server)
    }

    @Test("A table exported as CSV, JSON and INSERT statements reads back exactly, CSV and JSON through the bulk load (LOAD DATA where local_infile is on, INSERTs elsewhere): catches a MySQL type that doesn’t survive an export and an import",
          arguments: MySQLLive.Server.allCases)
    func exportImport(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await LiveTransferFixture.exportImport(on: server)
    }

    @Test("Tables copy into another database from their own definitions, with their rows, keys and foreign keys, and again into the emptied copy: catches a copy MySQL refuses or one that isn’t the same table",
          arguments: MySQLLive.Server.allCases)
    func copiesTables(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_copy_from", on: server) { source, from in
            _ = try await LiveTransferFixture.make(in: from, session: source)
            try await MySQLLive.withScratchDatabase("transfer_copy_into", on: server) { target, into in
                let refs = ["orders", "customers", "legacy"].map { RelationalObjectRef(database: from, schema: "", name: $0) }
                let report = try await RelationalTableCopy(sources: refs, targetDatabase: into, targetSchema: "").run(from: source, to: target)
                #expect(report.issues.isEmpty && report.failed == 0 && report.documents == 8, "\(report.issues)")
                #expect(try await LiveMySQLTransfer.rows(of: into, session: target) == LiveMySQLTransfer.rows(of: from, session: source))
                #expect(try await LiveMySQLTransfer.tableDefinitions(of: into, session: target) == LiveMySQLTransfer.tableDefinitions(of: from, session: source))
                let again = try await RelationalTableCopy(sources: [refs[2]], targetDatabase: into, targetSchema: "", existing: .truncate).run(from: source, to: target)
                #expect(again.issues.isEmpty && again.documents == 2)
            }
        }
    }

    @Test("A table reached through two sessions gives the same identity and another table a different one: catches a copy onto its own source through another connection",
          arguments: MySQLLive.Server.allCases)
    func identities(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_identity", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE a (id INT PRIMARY KEY)", "CREATE TABLE b (id INT PRIMARY KEY)"], in: database, session: session)
            let other = try await MySQLLive.session(for: server, database: database)
            let a = RelationalObjectRef(database: database, schema: "", name: "a")
            let first = try await session.query(MySQLTransferTypes.identitySQL(for: a, server: session.server), in: database).rows
            let second = try await other.query(MySQLTransferTypes.identitySQL(for: a, server: other.server), in: database).rows
            let b = try await other.query(MySQLTransferTypes.identitySQL(for: RelationalObjectRef(database: database, schema: "", name: "b"), server: other.server), in: database).rows
            await other.disconnect()
            #expect(first.count == 1 && first.first?.contains(nil) == false && first == second && first != b)
        }
    }

    @Test("With local_infile off the bulk load writes INSERTs and loads every value; asking for LOAD DATA alone says why it can’t: catches a load refused by a fresh install’s default (and Aurora MySQL 8.4’s)",
          arguments: MySQLLive.Server.allCases)
    func localFilesOff(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await !Self.takesLocalFiles(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_load_off", on: server) { session, database in
            _ = try await session.execute(Self.loadTable, in: database)
            let table = RelationalObjectRef(database: database, schema: "", name: "loaded")
            let connection = try await session.openConnection(database: database)
            let result = try await MySQLBulkLoader(dialect: MySQLDialect(server: session.server))
                .run(MySQLTransferTest.stream(Self.loadRows), into: table, columns: Self.loadColumns, on: connection)
            #expect(result.rows == 3 && result.method == .inserts)
            await #expect(throws: TransferError(MySQLLoadFacts.localFilesOffSentence(server: session.server))) {
                _ = try await MySQLBulkLoader(dialect: MySQLDialect(server: session.server), options: MySQLBulkLoader.Options(method: .loadData))
                    .run(MySQLTransferTest.stream(Self.loadRows), into: table, columns: Self.loadColumns, on: connection)
            }
            await connection.close()
            let rows = try await LiveMySQLTransfer.query(Self.readBack, in: database, session: session)
            #expect(rows.count == 3 && rows[0][1] == Self.loadRows[0][1] && rows[0][2] == "0x00FF0A5C" && rows[0][0] == "0" && rows[1][2] == "0x")
        }
    }
}
