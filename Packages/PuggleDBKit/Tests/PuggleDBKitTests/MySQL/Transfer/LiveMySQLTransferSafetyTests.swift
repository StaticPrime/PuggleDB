import Foundation
import Testing
@testable import PuggleDBKit

/// Transfers of what could lose data or run something else, against every live server the run started: dumps of names
/// that hold SQL, dumps read in a session with settings of its own and of several databases, scripts the server ends to
/// break a deadlock, and copies of values and into tables that can’t be undone.
@Suite("Live: MySQL transfer safety", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLTransferSafetyTests {
    @Test("A dump of tables, and of a database, whose names hold line breaks, quotes, joined marks and SQL restores them and runs nothing else, and a copy makes tables with columns named like lines of their definitions as they are: catches SQL held in a name run by whoever restores the dump",
          arguments: MySQLLive.Server.allCases)
    func namesThatHoldSQL(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let backtick = "`"
        let names = ["kept\nDROP TABLE victim;#", "kept\rDROP TABLE victim;#", "kept\u{2028}DROP TABLE victim;#", "kept*/ DROP TABLE victim; /*", "back`tick", "it's",
                     "kept" + backtick + "\u{301}; DROP TABLE victim;#", "kept;" + "\u{301}"]
        let column = "n\n) ENGINE=MyISAM,\n  KEY " + backtick + "x"
        try await MySQLLive.withScratchDatabase("transfer_names", on: server) { session, into in
            let from = into + "\nDROP TABLE victim;#"
            try await LiveMySQLTransfer.run(["CREATE DATABASE " + MySQLTransferSQL.quote(from), "CREATE TABLE victim (id INT PRIMARY KEY)", "INSERT INTO victim VALUES (7)"],
                                            in: into, session: session)
            do {
                try await LiveMySQLTransfer.run(names.enumerated().flatMap { index, name in
                    ["CREATE TABLE \(MySQLTransferSQL.quote(name)) (id INT PRIMARY KEY, \(MySQLTransferSQL.quote(column)) INT NULL)",
                     "INSERT INTO \(MySQLTransferSQL.quote(name)) VALUES (\(index), 1)"]
                }, in: from, session: session)
                try await MySQLLive.withScratchDatabase("transfer_names_copy", on: server) { target, copies in
                    let plain = names.filter { !MySQLQuoting.contains("\u{301}", in: $0) }
                    let refs = plain.map { RelationalObjectRef(database: from, schema: "", name: $0) }
                    let report = try await RelationalTableCopy(sources: refs, targetDatabase: copies, targetSchema: "").run(from: session, to: target)
                    #expect(report.documents == plain.count && report.issues.isEmpty, "\(report.issues)")
                    let definitions = try await LiveMySQLTransfer.tableDefinitions(of: from, session: session)
                    #expect(try await LiveMySQLTransfer.tableDefinitions(of: copies, session: target) == definitions.filter { plain.contains($0.key) })
                }
                try await RelationalTransferTest.withFolder { folder in
                    let file = folder.appendingPathComponent("dump.sql")
                    let report = try await MySQLDatabaseDump(scope: .database(from), options: MySQLDatabaseDumpOptions(dropsExisting: true), file: file).run(session: session)
                    #expect(report.documents == names.count && report.issues.isEmpty, "\(report.issues)")
                    let outcome = try await MySQLScriptRestore(script: .file(file), database: into).run(session: session)
                    #expect(outcome.failed == 0, "\(outcome.summary)")
                    let tables = try await LiveMySQLTransfer.query("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()", in: into, session: session)
                    #expect(Set(tables.compactMap { $0[0] }) == Set(names + ["victim"]))
                    #expect(try await LiveMySQLTransfer.query("SELECT id FROM victim", in: into, session: session) == [["7"]])
                    for (index, name) in names.enumerated() {
                        #expect(try await LiveMySQLTransfer.query("SELECT id FROM " + MySQLTransferSQL.quote(name), in: into, session: session) == [["\(index)"]], "\(name)")
                    }
                }
            } catch {
                _ = try? await session.execute("DROP DATABASE IF EXISTS " + MySQLTransferSQL.quote(from), in: "")
                throw error
            }
            _ = try await session.execute("DROP DATABASE IF EXISTS " + MySQLTransferSQL.quote(from), in: "")
        }
    }

    @Test("A dump of two databases, a view of the first reading the second, read in a session with ANSI_QUOTES and another time zone, restores both as they were: catches definitions written in the session’s own quotes or zone, and a view made before what it reads",
          arguments: MySQLLive.Server.allCases)
    func severalDatabasesInASessionOfItsOwn(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_quotes_a", on: server) { admin, first in
            try await MySQLLive.withScratchDatabase("transfer_quotes_b", on: server) { _, second in
                try await LiveMySQLTransfer.run([
                    "CREATE TABLE `order lines` (id INT PRIMARY KEY, until_day TIMESTAMP NOT NULL DEFAULT '2038-01-19 02:00:00', note VARCHAR(40) DEFAULT 'a \"b\"')",
                    "INSERT INTO `order lines` (id) VALUES (1), (2)",
                    "CREATE VIEW seen AS SELECT id FROM `order lines` WHERE note = 'a \"b\"'",
                ], in: second, session: admin)
                try await LiveMySQLTransfer.run([
                    "CREATE TABLE orders (id INT PRIMARY KEY)", "INSERT INTO orders VALUES (1)",
                    "CREATE VIEW lines_seen AS SELECT o.id AS order_id, s.id AS line_id FROM orders o JOIN `\(second)`.seen s ON s.id >= o.id",
                ], in: first, session: admin)
                func facts() async throws -> [String] {
                    try await LiveMySQLTransfer.definitions(of: first, session: admin) + LiveMySQLTransfer.definitions(of: second, session: admin)
                        + LiveMySQLTransfer.query("SELECT line_id FROM lines_seen ORDER BY 1", in: first, session: admin).map { $0[0] ?? "" }
                        + LiveMySQLTransfer.query("SELECT CONCAT(id, ' ', CAST(until_day AS CHAR), ' ', note) FROM `order lines` ORDER BY id", in: second, session: admin).map { $0[0] ?? "" }
                }
                let before = try await facts()
                var profile = MySQLLive.profile(for: server)
                profile.sqlMode = "ANSI_QUOTES,STRICT_TRANS_TABLES"
                profile.sessionTimeZone = "+05:00"
                let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
                try await RelationalTransferTest.withFolder { folder in
                    let file = folder.appendingPathComponent("dump.sql")
                    _ = try await MySQLDatabaseDump(scope: .schemas(database: first, [first, second]), options: MySQLDatabaseDumpOptions(createsDatabase: true), file: file)
                        .run(session: session)
                    await session.disconnect()
                    for name in [first, second] { _ = try await admin.execute("DROP DATABASE `\(name)`", in: "") }
                    // An account whose own settings are the server’s restores it.
                    let outcome = try await MySQLScriptRestore(script: .file(file), database: "information_schema").run(session: admin)
                    #expect(outcome.failed == 0, "\(outcome.summary)")
                }
                #expect(try await facts() == before)
            }
        }
    }

    @Test("A script in one transaction that the server ends to break a deadlock stops there, whatever it’s set to do about errors, and says what was undone: catches undone statements said to be applied, and the rest run on their own",
          arguments: MySQLLive.Server.allCases)
    func scriptEndedByADeadlock(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_script_deadlock", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE codes (id INT AUTO_INCREMENT PRIMARY KEY, code VARCHAR(20) NOT NULL UNIQUE)"], in: database, session: session)
            // Another session holds “b”, with many more rows than the script, so the script’s is the one the server ends.
            let other = try await session.openConnection(to: database)
            _ = try await other.execute("START TRANSACTION")
            _ = try await other.execute("INSERT INTO codes (code) VALUES " + (1...500).map { "('o\($0)')" }.joined(separator: ", "))
            _ = try await other.execute("INSERT INTO codes (code) VALUES ('b')")
            let script = ["a", "b", "c"].map { "INSERT INTO `\(database)`.codes (code) VALUES ('\($0)');\n" }.joined()
            let restore = MySQLScriptRestore(script: .text(script), database: database, options: MySQLScriptRestore.Options(stopsOnError: false, singleTransaction: true))
            async let running = restore.run(session: session)
            // Once the script waits for “b”, the other session wants its “a”.
            #expect(try await LiveMySQLTransfer.waitsForLock(in: database, session: session))
            _ = try await other.execute("INSERT INTO codes (code) VALUES ('a')")
            _ = try await other.execute("COMMIT")
            await other.close()
            let outcome = try await running
            #expect(outcome.endedTransaction && outcome.applied == 0 && outcome.undone == 1 && outcome.failed >= 1, "\(outcome)")
            #expect(outcome.summary.hasPrefix("Stopped at line 2: ") && outcome.summary.contains("so the statement before it was undone"), "\(outcome.summary)")
            #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*), COUNT(CASE WHEN code = 'c' THEN 1 END) FROM codes", in: database, session: session) == [["502", "0"]])
        }
    }

    @Test("A copy into a table without transactions (MyISAM) that’s refused a row says the rows before it stay, and they do: catches a failed copy said to keep nothing",
          arguments: MySQLLive.Server.allCases)
    func copyIntoATableWithoutTransactions(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_engine_from", on: server) { source, from in
            try await LiveMySQLTransfer.run(["CREATE TABLE visits (id INT PRIMARY KEY)", "INSERT INTO visits VALUES (1), (2), (3)"], in: from, session: source)
            try await MySQLLive.withScratchDatabase("transfer_engine_into", on: server) { target, into in
                try await LiveMySQLTransfer.run(["CREATE TABLE visits (id INT PRIMARY KEY) ENGINE=MyISAM", "INSERT INTO visits VALUES (3)"], in: into, session: target)
                let report = try await RelationalTableCopy(sources: [RelationalObjectRef(database: from, schema: "", name: "visits")], targetDatabase: into, targetSchema: "",
                                                           existing: .append).run(from: source, to: target)
                #expect(report.failed == 1 && report.issues.first?.message.contains("Duplicate entry '3'") == true
                        && report.issues.first?.message.hasSuffix("Rows that went into \(into).visits stay there, as its storage engine, MyISAM, has no transactions.") == true,
                        "\(report.issues)")
                #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*) FROM visits", in: into, session: target) == [["3"]])
            }
        }
    }

    @Test("A BLOB over half of max_allowed_packet copies whole, or isn’t copied and the report says why: catches a copy that puts NULL in its place and says every row was copied",
          arguments: MySQLLive.Server.allCases)
    func bigBlob(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let bytes = 33 << 20
        try await MySQLLive.withScratchDatabase("transfer_blob_from", on: server) { source, from in
            try await LiveMySQLTransfer.run(["CREATE TABLE files (id INT PRIMARY KEY, body LONGBLOB NULL)", "INSERT INTO files VALUES (1, REPEAT('x', \(bytes))), (2, NULL)"], in: from,
                                            session: source)
            try await MySQLLive.withScratchDatabase("transfer_blob_into", on: server) { target, into in
                let facts = "SELECT id, LENGTH(body), SHA2(body, 256) FROM files ORDER BY id"
                let report = try await RelationalTableCopy(sources: [RelationalObjectRef(database: from, schema: "", name: "files")], targetDatabase: into, targetSchema: "")
                    .run(from: source, to: target)
                if report.failed == 0 {
                    #expect(report.documents == 2 && report.issues.isEmpty, "\(report.issues)")
                    #expect(try await LiveMySQLTransfer.query(facts, in: into, session: target) == LiveMySQLTransfer.query(facts, in: from, session: source))
                } else {
                    #expect(report.documents == 0 && report.issues.first?.message.contains("max_allowed_packet") == true, "\(report.issues)")
                    #expect(try await LiveMySQLTransfer.query("SHOW TABLES", in: into, session: target).isEmpty)
                }
            }
        }
    }
}
