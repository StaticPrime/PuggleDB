import Foundation
import Testing
@testable import PuggleDBKit

/// Orders and their lines, written by a session of its own while a dump or a copy reads them: every transaction adds an
/// order, the lines it says it has, and one to the ledger’s count of orders, so any moment’s rows agree with one another
/// and rows of two moments don’t.
enum LiveOrders {
    static let tables = [
        "CREATE TABLE ledger (id INT PRIMARY KEY, orders INT NOT NULL)",
        "CREATE TABLE orders (id INT AUTO_INCREMENT PRIMARY KEY, line_count INT NOT NULL, note VARCHAR(200) NOT NULL)",
        """
        CREATE TABLE order_lines (id INT AUTO_INCREMENT PRIMARY KEY, order_id INT NOT NULL, note VARCHAR(200) NOT NULL,
          KEY order_id (order_id), CONSTRAINT order_lines_order FOREIGN KEY (order_id) REFERENCES orders (id))
        """,
    ]
    static let linesPerOrder = 3

    /// Makes the tables with `count` orders.
    static func make(_ count: Int, in database: String, session: any MySQLSession) async throws {
        try await LiveMySQLTransfer.run(tables, in: database, session: session)
        let digits = "(SELECT 0 AS d UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 "
            + "UNION ALL SELECT 8 UNION ALL SELECT 9)"
        try await LiveMySQLTransfer.run([
            "INSERT INTO ledger VALUES (1, \(count))",
            "INSERT INTO orders (id, line_count, note) SELECT n, \(linesPerOrder), REPEAT('o', 150) FROM (SELECT 1 + a.d + 10 * b.d + 100 * c.d + 1000 * e.d AS n FROM \(digits) a, "
                + "\(digits) b, \(digits) c, \(digits) e) numbers WHERE n <= \(count)",
            "INSERT INTO order_lines (order_id, note) SELECT o.id, REPEAT('l', 150) FROM orders o, (SELECT 1 AS d UNION ALL SELECT 2 UNION ALL SELECT 3) copies",
        ], in: database, session: session)
    }

    /// What tells one moment’s rows from a mix: the ledger’s count, the orders, the lines, the orders whose lines aren’t
    /// as many as they say, and the lines without an order.
    struct Facts: Equatable {
        var ledger: Int
        var orders: Int
        var lines: Int
        var ordersWithOtherLines: Int
        var linesWithoutOrder: Int

        /// The rows agree with one another, as a moment’s do.
        var isOneMoment: Bool { ledger == orders && lines == orders * LiveOrders.linesPerOrder && ordersWithOtherLines == 0 && linesWithoutOrder == 0 }
    }

    static func facts(of database: String, session: any MySQLSession) async throws -> Facts {
        let row = try await LiveMySQLTransfer.query("""
            SELECT (SELECT orders FROM ledger), (SELECT COUNT(*) FROM orders), (SELECT COUNT(*) FROM order_lines),
              (SELECT COUNT(*) FROM orders o WHERE o.line_count <> (SELECT COUNT(*) FROM order_lines l WHERE l.order_id = o.id)),
              (SELECT COUNT(*) FROM order_lines l LEFT JOIN orders o ON o.id = l.order_id WHERE o.id IS NULL)
            """, in: database, session: session).first ?? []
        let numbers = row.map { $0.flatMap { Int($0) } ?? -1 }
        return Facts(ledger: numbers[0], orders: numbers[1], lines: numbers[2], ordersWithOtherLines: numbers[3], linesWithoutOrder: numbers[4])
    }

    /// Writes orders on a connection of its own, a transaction each, until it’s stopped.
    final class Writer: Sendable {
        private let committed = LockedValue(0)
        private let stopped = LockedValue(false)
        private let task: Task<Void, any Error>

        init(session: any MySQLSession, database: String) {
            let committed = committed
            let stopped = stopped
            task = Task {
                let connection = try await session.openConnection(to: database)
                do {
                    while !stopped.value {
                        _ = try await connection.execute("START TRANSACTION")
                        _ = try await connection.execute("INSERT INTO orders (line_count, note) VALUES (\(LiveOrders.linesPerOrder), 'written meanwhile')")
                        let values = (1...LiveOrders.linesPerOrder).map { _ in "(LAST_INSERT_ID(), 'written meanwhile')" }.joined(separator: ", ")
                        _ = try await connection.execute("INSERT INTO order_lines (order_id, note) VALUES \(values)")
                        _ = try await connection.execute("UPDATE ledger SET orders = orders + 1")
                        _ = try await connection.execute("COMMIT")
                        committed.withLock { $0 += 1 }
                    }
                } catch {
                    await connection.close()
                    throw error
                }
                await connection.close()
            }
        }

        /// Transactions committed so far.
        var commits: Int { committed.value }

        /// Waits until `more` transactions have committed since now.
        func wait(for more: Int) async throws {
            let target = commits + more
            while commits < target {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        /// Stops it after the transaction it’s in.
        func stop() async throws {
            stopped.set(true)
            try await task.value
        }
    }

    /// Runs `body` while a writer writes, stopping it after however `body` ends.
    static func writing(in database: String, session: any MySQLSession, _ body: (Writer) async throws -> Void) async throws {
        let writer = Writer(session: session, database: database)
        do {
            try await writer.wait(for: 1)
            try await body(writer)
        } catch {
            try? await writer.stop()
            throw error
        }
        try await writer.stop()
    }
}

/// The dump’s own definitions, each table’s handed over only once the writer has committed more: what it writes between
/// two tables’ reads is always there to be read.
private struct WaitingDefinitions: MySQLDatabaseDumpDefinitions {
    let writer: LiveOrders.Writer

    func statements(for object: MySQLDatabaseDumpObject, on connection: any RelationalConnection) async throws -> [String] {
        try await writer.wait(for: 5)
        return try await MySQLShownDefinitions().statements(for: object, on: connection)
    }
}

/// MySQL’s dumps, copies and imports with other work going on at once, against every live server the run started: a
/// dump and a copy read while another session writes, several files imported side by side into tables that refer to one
/// another and into one table, and tables copied between two connections, of one server and of two.
@Suite("Live: MySQL transfer concurrency", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLTransferConcurrencyTests {
    static let csv = RelationalImportFormat.csv(delimiter: ",", hasHeader: true, nullText: "")

    @Test("A dump read while another session writes, between one table’s rows and the next’s, restores as one moment’s rows: every order with its lines, as the ledger counts them, at the server’s isolation and at READ COMMITTED: catches a dump whose tables are of different moments",
          arguments: MySQLLive.Server.allCases)
    func dumpWhileWriting(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        for isolation in [nil, "READ-COMMITTED"] as [String?] {
            try await MySQLLive.withScratchDatabase("transfer_busy_from", on: server) { admin, from in
                try await LiveOrders.make(800, in: from, session: admin)
                var profile = MySQLLive.profile(for: server, database: from)
                if let isolation { profile.initStatements = "SET SESSION transaction_isolation = '\(isolation)'" }
                let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
                try await MySQLLive.withScratchDatabase("transfer_busy_into", on: server) { target, into in
                    try await RelationalTransferTest.withFolder { folder in
                        let file = folder.appendingPathComponent("busy.sql")
                        let before = LockedValue(0)
                        let after = LockedValue(0)
                        try await LiveOrders.writing(in: from, session: admin) { writer in
                            before.set(writer.commits)
                            _ = try await MySQLDatabaseDump(scope: .database(from), file: file).run(session: session, definitions: WaitingDefinitions(writer: writer),
                                                                                                    stop: TransferStopSignal(), progress: { _ in })
                            after.set(writer.commits)
                        }
                        let outcome = try await MySQLScriptRestore(script: .file(file), database: into).run(session: target)
                        #expect(outcome.failed == 0, "\(outcome.summary)")
                        let facts = try await LiveOrders.facts(of: into, session: target)
                        #expect(facts.isOneMoment, "\(isolation ?? "the server’s isolation"): \(facts)")
                        // The moment is the dump’s start: what was written while it read isn’t in it.
                        #expect(facts.orders >= 800 + before.value && facts.orders <= 800 + after.value - 10, "\(facts), \(before.value) to \(after.value) written")
                        #expect(after.value >= before.value + 15)
                        #expect(try await LiveOrders.facts(of: from, session: admin).isOneMoment)
                    }
                }
                await session.disconnect()
            }
        }
    }

    @Test("Tables copied while another session writes are one moment’s rows too, and the foreign key between the copies is added: catches a line copied without its order",
          arguments: MySQLLive.Server.allCases)
    func copyWhileWriting(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_busy_copy", on: server) { source, from in
            try await LiveOrders.make(3000, in: from, session: source)
            try await MySQLLive.withScratchDatabase("transfer_busy_paste", on: server) { target, into in
                let refs = ["order_lines", "orders", "ledger"].map { RelationalObjectRef(database: from, schema: "", name: $0) }
                let report = LockedValue(TransferReport())
                let written = LockedValue(0)
                try await LiveOrders.writing(in: from, session: source) { writer in
                    let before = writer.commits
                    report.set(try await RelationalTableCopy(sources: refs, targetDatabase: into, targetSchema: "").run(from: source, to: target))
                    written.set(writer.commits - before)
                }
                #expect(report.value.issues.isEmpty && report.value.failed == 0, "\(report.value.issues)")
                let facts = try await LiveOrders.facts(of: into, session: target)
                #expect(facts.isOneMoment && written.value > 0, "\(facts), \(written.value) written")
                let keys = try await LiveMySQLTransfer.query("SELECT COUNT(*) FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = DATABASE()", in: into,
                                                             session: target)
                #expect(keys == [["1"]])
            }
        }
    }

    // MARK: Several files

    /// Several files imported at once, each by its name into a table of its database.
    static func importFiles(_ files: [(name: String, text: String, table: String)], into database: String, session: any MySQLSession, createsTables: Set<String> = [],
                            method: RelationalImportMethod = .bulkLoad, emptiesFirst: Bool = false) async throws -> TransferReport {
        try await RelationalTransferTest.withFolder { folder in
            let jobs = try files.map { file in
                (name: file.name, job: RelationalImportJob(file: try RelationalTransferTest.file(file.name, file.text, in: folder), format: csv,
                                                           target: RelationalObjectRef(database: database, schema: "", name: file.table),
                                                           createsTable: createsTables.contains(file.table), method: method, truncatesFirst: emptiesFirst))
            }
            return try await RelationalImportJob.run(jobs, session: session)
        }
    }

    @Test("Files imported at once go into new tables, one new table together, and tables that are there, each row once and the parts in order: catches files that trip over one another’s tables",
          arguments: MySQLLive.Server.allCases)
    func severalFiles(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_files", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE there (id INT AUTO_INCREMENT PRIMARY KEY, code VARCHAR(20) NOT NULL UNIQUE, n INT NOT NULL, KEY n (n))"], in: database,
                                            session: session)
            func rows(_ range: ClosedRange<Int>) -> String { "code,n\n" + range.map { "c\($0),\($0)\n" }.joined() }
            let report = try await Self.importFiles([
                ("new a.csv", rows(1...2000), "fresh"), ("new b.csv", rows(2001...3000), "fresh"), ("alone.csv", rows(1...500), "alone"),
                ("there a.csv", rows(1...3000), "there"), ("there b.csv", rows(3001...6000), "there"), ("there c.csv", rows(6001...9000), "there"),
            ], into: database, session: session, createsTables: ["fresh", "alone"])
            #expect(report.documents == 12_500 && report.failed == 0 && report.parts.allSatisfy { $0.problem == nil }, "\(report.issues)")
            #expect(report.parts.map(\.documents) == [2000, 1000, 500, 3000, 3000, 3000])
            let counts = try await LiveMySQLTransfer.query("SELECT (SELECT COUNT(DISTINCT code) FROM fresh), (SELECT COUNT(*) FROM alone), (SELECT COUNT(DISTINCT code) FROM there), "
                                                           + "(SELECT COUNT(DISTINCT id) FROM there)", in: database, session: session)
            #expect(counts == [["3000", "500", "9000", "9000"]])
            #expect(report.notes.count == 1 && report.notes[0].hasPrefix("12,500 rows went in "), "\(report.notes)")
        }
    }

    @Test("Files going into tables that refer to one another, the largest of them first, all go in: catches rows refused for a row of another file still on its way",
          arguments: MySQLLive.Server.allCases)
    func relatedFiles(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_related", on: server) { session, database in
            try await LiveMySQLTransfer.run([
                "CREATE TABLE owners (id INT PRIMARY KEY, name VARCHAR(20) NOT NULL)",
                "CREATE TABLE pets (id INT PRIMARY KEY, owner_id INT NOT NULL, mother_id INT NULL, CONSTRAINT pets_owner FOREIGN KEY (owner_id) REFERENCES owners (id), "
                    + "CONSTRAINT pets_mother FOREIGN KEY (mother_id) REFERENCES pets (id))",
                "CREATE TABLE visits (id INT PRIMARY KEY, pet_id INT NOT NULL, note VARCHAR(100) NULL, CONSTRAINT visits_pet FOREIGN KEY (pet_id) REFERENCES pets (id))",
            ], in: database, session: session)
            let owners = "id,name\n" + (1...2000).map { "\($0),owner \($0)\n" }.joined()
            let pets = "id,owner_id,mother_id\n" + (1...6000).map { "\($0),\(1 + $0 % 2000),\($0 > 1 ? String($0 / 2) : "")\n" }.joined()
            let visits = "id,pet_id,note\n" + (1...12_000).map { "\($0),\(1 + (12_000 - $0) % 6000),\(String(repeating: "v", count: 60))\n" }.joined()
            let report = try await Self.importFiles([("visits.csv", visits, "visits"), ("pets.csv", pets, "pets"), ("owners.csv", owners, "owners")], into: database, session: session)
            #expect(report.documents == 20_000 && report.failed == 0, "\(report.failed) failed: \(report.issues.prefix(3))")
            #expect(report.parts.map(\.name) == ["visits.csv", "pets.csv", "owners.csv"] && report.parts.map(\.documents) == [12_000, 6000, 2000])
        }
    }

    @Test("Files going into tables that refer to one another, and to themselves, empty them first with the foreign keys checked, then all go in; a table another refers to isn’t emptied, and nothing changes: catches rows that can’t be deleted for those that refer to them (1451), or rows deleted under another table’s",
          arguments: MySQLLive.Server.allCases)
    func relatedFilesEmptiedFirst(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_emptied", on: server) { session, database in
            try await LiveMySQLTransfer.run([
                "CREATE TABLE owners (id INT PRIMARY KEY, name VARCHAR(20) NOT NULL)",
                "CREATE TABLE vets (id INT PRIMARY KEY, name VARCHAR(20) NOT NULL)",
                "CREATE TABLE pets (id INT PRIMARY KEY, owner_id INT NOT NULL, mother_id INT NULL, CONSTRAINT pets_owner FOREIGN KEY (owner_id) REFERENCES owners (id), "
                    + "CONSTRAINT pets_mother FOREIGN KEY (mother_id) REFERENCES pets (id))",
                "CREATE TABLE visits (id INT PRIMARY KEY, pet_id INT NOT NULL, vet_id INT NOT NULL, CONSTRAINT visits_pet FOREIGN KEY (pet_id) REFERENCES pets (id), "
                    + "CONSTRAINT visits_vet FOREIGN KEY (vet_id) REFERENCES vets (id))",
            ], in: database, session: session)
            /// Rows numbered from `start`; some pets are older than their mothers, so no order of their keys empties them at once.
            func files(from start: Int) -> [(name: String, text: String, table: String)] {
                let ids = start..<(start + 1000)
                let mother = { (id: Int) in id % 10 == 0 ? (id + 5 < ids.upperBound ? "\(id + 5)" : "") : id % 10 == 5 || id == ids.lowerBound ? "" : "\(id - 1)" }
                // A pet comes after its mother in the file.
                let pets = ids.sorted { ($0 / 10, $0 % 10 == 5 ? -1 : $0 % 10) < ($1 / 10, $1 % 10 == 5 ? -1 : $1 % 10) }
                return [("visits.csv", "id,pet_id,vet_id\n" + ids.map { "\($0),\($0),\($0)\n" }.joined(), "visits"),
                        ("pets.csv", "id,owner_id,mother_id\n" + pets.map { "\($0),\($0),\(mother($0))\n" }.joined(), "pets"),
                        ("vets.csv", "id,name\n" + ids.map { "\($0),vet\n" }.joined(), "vets"), ("owners.csv", "id,name\n" + ids.map { "\($0),owner\n" }.joined(), "owners")]
            }
            let counts = "SELECT (SELECT COUNT(*) FROM owners), (SELECT COUNT(*) FROM vets), (SELECT COUNT(*) FROM pets), (SELECT COUNT(*) FROM visits), (SELECT MIN(id) FROM pets)"
            for start in [1, 10_001, 20_001] {
                let report = try await Self.importFiles(files(from: start), into: database, session: session, emptiesFirst: true)
                #expect(report.documents == 4000 && report.failed == 0 && report.parts.allSatisfy { $0.problem == nil },
                        "\(start): \(report.documents) in, \(report.failed) failed: \(report.parts.compactMap(\.problem)) \(report.issues.prefix(3))")
                #expect(try await LiveMySQLTransfer.query(counts, in: database, session: session) == [["1000", "1000", "1000", "1000", "\(start)"]])
            }
            // Another table refers to one of them: nothing is emptied, and the rows it refers to stay.
            try await LiveMySQLTransfer.run(["CREATE TABLE bills (id INT PRIMARY KEY, owner_id INT NOT NULL, CONSTRAINT bills_owner FOREIGN KEY (owner_id) REFERENCES owners (id))",
                                             "INSERT INTO bills VALUES (1, 20500)"], in: database, session: session)
            let error = await #expect(throws: (any Error).self) { _ = try await Self.importFiles(files(from: 30_001), into: database, session: session, emptiesFirst: true) }
            #expect(error?.localizedDescription == "\(database).owners can’t be emptied first: \(database).bills refers to it (key bills_owner), and the import doesn’t empty \(database).bills.",
                    "\(error?.localizedDescription ?? "")")
            #expect(try await LiveMySQLTransfer.query(counts, in: database, session: session) == [["1000", "1000", "1000", "1000", "20001"]])
        }
    }

    @Test("Rows that refer to themselves, through a column that may be NULL or one that may not, and tables whose rows refer to one another in a circle are emptied first and filled, the new rows checked; a table another refers to isn’t emptied, naming the key, nor for an account without PROCESS, saying so: catches “Empty the table first” refused (1451) for a row that is its own manager, or another table’s rows left pointing at nothing",
          arguments: MySQLLive.Server.allCases)
    func circlesEmptiedFirst(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_circles", on: server) { session, database in
            try await LiveMySQLTransfer.run([
                "CREATE TABLE staff (id INT PRIMARY KEY, boss_id INT NOT NULL, CONSTRAINT staff_boss FOREIGN KEY (boss_id) REFERENCES staff (id))",
                "INSERT INTO staff VALUES (1, 1), (2, 1), (3, 2)",
                "CREATE TABLE mentors (id INT PRIMARY KEY, mentor_id INT NULL, CONSTRAINT mentors_mentor FOREIGN KEY (mentor_id) REFERENCES mentors (id))",
                "INSERT INTO mentors VALUES (1, 1), (2, NULL)",
                "CREATE TABLE departments (id INT PRIMARY KEY, manager_id INT NULL)",
                "CREATE TABLE people (id INT PRIMARY KEY, department_id INT NOT NULL, CONSTRAINT people_department FOREIGN KEY (department_id) REFERENCES departments (id))",
                "ALTER TABLE departments ADD CONSTRAINT departments_manager FOREIGN KEY (manager_id) REFERENCES people (id)",
                "INSERT INTO departments VALUES (1, NULL)", "INSERT INTO people VALUES (1, 1)", "UPDATE departments SET manager_id = 1",
            ], in: database, session: session)
            func ids(_ table: String) async throws -> [String] {
                try await LiveMySQLTransfer.query("SELECT id FROM \(table) ORDER BY id", in: database, session: session).map { $0[0] ?? "NULL" }
            }
            // An account without PROCESS can’t see whether another table refers to them.
            if let limited = try await MySQLLive.limitedSession(for: server, database: database) {
                let error = await #expect(throws: (any Error).self) {
                    _ = try await Self.importFiles([("mentors.csv", "id,mentor_id\n7,7\n", "mentors")], into: database, session: limited, emptiesFirst: true)
                }
                #expect(error?.localizedDescription == "\(database).mentors can’t be emptied first: its rows can only go with the foreign keys unchecked, "
                    + "and only an account with the PROCESS privilege can see that no other table refers to it.", "\(error?.localizedDescription ?? "")")
                await limited.disconnect()
                #expect(try await ids("mentors") == ["1", "2"])
            }
            // A row that is its own boss (NOT NULL), and one that is its own mentor (NULL allowed); the new rows are checked.
            let staff = try await Self.importFiles([("staff.csv", "id,boss_id\n10,10\n11,10\n12,99\n", "staff")], into: database, session: session, emptiesFirst: true)
            #expect(staff.documents == 2 && staff.issues.map(\.location) == ["row 4"] && staff.issues.first?.message.contains("foreign key constraint fails") == true,
                    "\(staff.issues)")
            #expect(try await ids("staff") == ["10", "11"])
            let mentors = try await Self.importFiles([("mentors.csv", "id,mentor_id\n7,7\n8,\n", "mentors")], into: database, session: session, emptiesFirst: true)
            #expect(mentors.documents == 2 && mentors.failed == 0, "\(mentors.issues)")
            #expect(try await ids("mentors") == ["7", "8"])
            // Departments and the people who manage them, a file each.
            let circle = try await Self.importFiles([("people.csv", "id,department_id\n50,5\n51,5\n", "people"), ("departments.csv", "id,manager_id\n5,\n", "departments")],
                                                    into: database, session: session, emptiesFirst: true)
            #expect(circle.documents == 3 && circle.failed == 0 && circle.parts.allSatisfy { $0.problem == nil }, "\(circle.issues) \(circle.parts.compactMap(\.problem))")
            #expect(try await ids("departments") == ["5"])
            #expect(try await ids("people") == ["50", "51"])
            // Another table refers to the staff: nothing changes.
            try await LiveMySQLTransfer.run(["CREATE TABLE badges (id INT PRIMARY KEY, staff_id INT NOT NULL, CONSTRAINT badges_staff FOREIGN KEY (staff_id) REFERENCES staff (id))",
                                             "INSERT INTO badges VALUES (1, 11)"], in: database, session: session)
            let error = await #expect(throws: (any Error).self) {
                _ = try await Self.importFiles([("staff.csv", "id,boss_id\n20,20\n", "staff")], into: database, session: session, emptiesFirst: true)
            }
            #expect(error?.localizedDescription == "\(database).staff can’t be emptied first: \(database).badges refers to it (key badges_staff), and the import doesn’t empty \(database).badges.",
                    "\(error?.localizedDescription ?? "")")
            #expect(try await ids("staff") == ["10", "11"])
            #expect(try await ids("badges") == ["1"])
        }
    }

    @Test("Files with rows in common going into one table at once keep each key once, report the others, and none is lost whole: catches files that deadlock over the keys they share",
          arguments: MySQLLive.Server.allCases)
    func sharedKeys(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_shared", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE codes (id INT AUTO_INCREMENT PRIMARY KEY, code VARCHAR(20) NOT NULL UNIQUE, n INT NULL, KEY n (n))"], in: database,
                                            session: session)
            // Three files, each in an order of its own; 300 keys are in all of them.
            func text(_ own: ClosedRange<Int>, reversed: Bool) -> String {
                let codes = Array(own).map { "o\($0)" } + (1...300).map { "s\($0)" }
                return "code,n\n" + (reversed ? codes.reversed() : codes).map { "\($0),1\n" }.joined()
            }
            let report = try await Self.importFiles([("a.csv", text(1...2000, reversed: false), "codes"), ("b.csv", text(2001...4000, reversed: true), "codes"),
                                                     ("c.csv", text(4001...6000, reversed: false), "codes")], into: database, session: session)
            #expect(report.documents == 6300 && report.failed == 600 && report.parts.allSatisfy { $0.problem == nil },
                    "\(report.documents) in, \(report.failed) failed: \(report.parts.compactMap(\.problem)) \(report.issues.prefix(2))")
            let counts = try await LiveMySQLTransfer.query("SELECT COUNT(*), COUNT(DISTINCT code) FROM codes", in: database, session: session)
            #expect(counts == [["6300", "6300"]])
        }
    }

    @Test("Files that hold the same keys in opposite orders, which deadlock in one table, all go in, each key once: catches a file lost because the server broke a deadlock with another",
          arguments: MySQLLive.Server.allCases)
    func oppositeOrders(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_opposite", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE codes (id INT AUTO_INCREMENT PRIMARY KEY, code VARCHAR(20) NOT NULL UNIQUE)"], in: database, session: session)
            let there = (1...2000).map { "k\($0)\n" }
            let report = try await Self.importFiles([("there.csv", "code\n" + there.joined(), "codes"), ("back.csv", "code\n" + there.reversed().joined(), "codes")], into: database,
                                                    session: session)
            #expect(report.documents == 2000 && report.failed == 2000 && report.parts.allSatisfy { $0.problem == nil },
                    "\(report.documents) in, \(report.failed) failed: \(report.parts.compactMap(\.problem)) \(report.notes)")
            #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*), COUNT(DISTINCT code) FROM codes", in: database, session: session) == [["2000", "2000"]])
        }
    }

    @Test("An import the server ends to break a deadlock with another session starts over, its rows in once, and says so: catches an import lost to another session’s locks",
          arguments: MySQLLive.Server.allCases)
    func startsOverAfterADeadlock(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_deadlock", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE codes (id INT AUTO_INCREMENT PRIMARY KEY, code VARCHAR(20) NOT NULL UNIQUE)"], in: database, session: session)
            // Another session holds “b”, with many more rows than the import, so the import is the one the server ends.
            let other = try await session.openConnection(to: database)
            _ = try await other.execute("START TRANSACTION")
            _ = try await other.execute("INSERT INTO codes (code) VALUES " + (1...500).map { "('o\($0)')" }.joined(separator: ", "))
            _ = try await other.execute("INSERT INTO codes (code) VALUES ('b')")
            try await RelationalTransferTest.withFolder { folder in
                let file = try RelationalTransferTest.file("codes.csv", "code\na\nb\nc\n", in: folder)
                let job = RelationalImportJob(file: file, format: Self.csv, target: RelationalObjectRef(database: database, schema: "", name: "codes"), batchSize: 1)
                async let importing = job.run(session: session)
                // Once the import waits for “b”, the other session wants its “a”.
                #expect(try await LiveMySQLTransfer.waitsForLock(in: database, session: session))
                _ = try await other.execute("INSERT INTO codes (code) VALUES ('a')")
                _ = try await other.execute("COMMIT")
                await other.close()
                let report = try await importing
                #expect(report.documents == 1 && report.issues.map(\.location) == ["row 2", "row 3"], "\(report.documents) in: \(report.issues)")
                #expect(report.notes.contains("The server ended an import’s transaction to break a deadlock, so the import started over."), "\(report.notes)")
            }
            #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*), COUNT(DISTINCT code) FROM codes", in: database, session: session) == [["503", "503"]])
        }
    }

    // MARK: Two connections

    @Test("Tables copy from one connection to another of the same server, into another database and beside themselves under another name, and a copy onto the table itself is refused: catches a table read and written at once through two connections",
          arguments: MySQLLive.Server.allCases)
    func copiesBetweenConnections(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_two_from", on: server) { source, from in
            _ = try await LiveTransferFixture.make(in: from, session: source)
            try await MySQLLive.withScratchDatabase("transfer_two_into", on: server) { target, into in
                try await Self.checkCopies(from: source, from, to: target, into)
                // Beside themselves, through the other connection.
                let legacy = RelationalObjectRef(database: from, schema: "", name: "legacy")
                let beside = try await RelationalTableCopy(sources: [legacy], targetDatabase: from, targetSchema: "", renames: [legacy: "legacy_copy"]).run(from: source, to: target)
                #expect(beside.issues.isEmpty && beside.documents == 2, "\(beside.issues)")
                for existing in [RelationalExistingTablePolicy.append, .truncate, .replace] {
                    let error = await #expect(throws: TransferError.self) {
                        _ = try await RelationalTableCopy(sources: [legacy], targetDatabase: from, targetSchema: "", existing: existing).run(from: source, to: target)
                    }
                    #expect(error?.message.contains("reached another way") == true, "\(existing): \(error?.message ?? "no error")")
                }
                #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*) FROM legacy", in: from, session: source) == [["2"]])
            }
        }
    }

    @Test("An ordinary account’s copy onto the tables themselves through two connections is refused before anything changes, whatever kind of table: catches a source dropped or emptied by a copy that couldn’t tell it was the same one",
          arguments: MySQLLive.Server.allCases)
    func ontoItselfAsOrdinaryAccount(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), !server.isAuroraLike, MySQLLive.limitedUser != nil else { return }
        try await MySQLLive.withScratchDatabase("transfer_own", on: server) { admin, database in
            try await LiveMySQLTransfer.run([
                "CREATE TABLE plain (id INT PRIMARY KEY)", "CREATE TABLE parts (id INT PRIMARY KEY) PARTITION BY HASH (id) PARTITIONS 2",
                "CREATE TABLE `my-table` (id INT PRIMARY KEY)", "CREATE TABLE other_engine (id INT PRIMARY KEY) ENGINE=MyISAM", "CREATE VIEW seen AS SELECT id FROM plain",
                "INSERT INTO plain VALUES (1), (2)", "INSERT INTO parts VALUES (1), (2)", "INSERT INTO `my-table` VALUES (1), (2)", "INSERT INTO other_engine VALUES (1), (2)",
            ], in: database, session: admin)
            let one = try #require(try await MySQLLive.limitedSession(for: server, database: database))
            let two = try #require(try await MySQLLive.limitedSession(for: server, database: database))
            for name in ["plain", "parts", "my-table", "other_engine", "seen"] {
                let ref = RelationalObjectRef(database: database, schema: "", name: name)
                for existing in [RelationalExistingTablePolicy.replace, .truncate, .append] {
                    let error = await #expect(throws: TransferError.self) {
                        _ = try await RelationalTableCopy(sources: [ref], targetDatabase: database, targetSchema: "", existing: existing).run(from: one, to: two)
                    }
                    #expect(error?.message.contains("reached another way") == true, "\(name), \(existing): \(error?.message ?? "no error")")
                }
                #expect(try await LiveMySQLTransfer.query("SELECT COUNT(*) FROM `\(name)`", in: database, session: admin) == [["2"]], "\(name)")
            }
            await one.disconnect()
            await two.disconnect()
        }
    }

    @Test("Tables copy from one server to another, both ways, with every value, key and foreign key as they were: catches a copy that only works within one server",
          arguments: MySQLLive.Server.allCases)
    func copiesBetweenServers(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        for other in MySQLLive.servers where other != server {
            try await MySQLLive.withScratchDatabase("transfer_servers_from", on: server) { source, from in
                _ = try await LiveTransferFixture.make(in: from, session: source)
                try await MySQLLive.withScratchDatabase("transfer_servers_into", on: other) { target, into in
                    try await Self.checkCopies(from: source, from, to: target, into)
                }
            }
        }
    }

    /// Copies the fixture’s tables from one session’s database to another’s, and checks every row and definition came
    /// along.
    private static func checkCopies(from source: any MySQLSession, _ from: String, to target: any MySQLSession, _ into: String) async throws {
        let refs = ["orders", "customers", "legacy"].map { RelationalObjectRef(database: from, schema: "", name: $0) }
        let report = try await RelationalTableCopy(sources: refs, targetDatabase: into, targetSchema: "").run(from: source, to: target)
        #expect(report.issues.isEmpty && report.failed == 0 && report.documents == 8, "\(report.issues)")
        #expect(try await LiveMySQLTransfer.rows(of: into, session: target) == LiveMySQLTransfer.rows(of: from, session: source))
        let copies = try await LiveMySQLTransfer.tableDefinitions(of: into, session: target)
        for (name, definition) in try await LiveMySQLTransfer.tableDefinitions(of: from, session: source) where refs.contains(where: { $0.name == name }) {
            #expect(copies[name] == definition)
        }
    }
}
