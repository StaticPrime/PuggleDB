import Foundation
import Testing
@testable import PuggleDBKit

/// The shared import on MySQL: MySQL’s types for a file’s columns, and a guessed column widened part way, which MySQL
/// commits for.
@Suite("MySQL imports", .timeLimit(.minutes(1)))
struct MySQLTableImportTests {
    @Test("An import’s preview names MySQL’s types for the file’s columns: catches T-SQL or standard names offered for a MySQL table")
    func previewTypes() throws {
        try RelationalTransferTest.withFolderSync { folder in
            let file = try RelationalTransferTest.file("people.csv", "id,name,joined,score,ok,doc\n1,Ann,2026-12-01 10:00:00.5,1.25,true,\"{\"\"a\"\": 1}\"\n", in: folder)
            let preview = try RelationalImportJob.preview(of: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), dialect: MySQLDialect(server: nil))
            #expect(preview.columns.map(\.guessedType) == ["int", "varchar(50)", "datetime(1)", "decimal(3,2)", "tinyint(1)", "json"])
        }
    }

    @Test("A guessed column widened part way through a long file (an ALTER TABLE, which MySQL commits for) leaves the rest of the import in a transaction, and a later bad row is reported, not taken for a lost transaction: catches an import that stops claiming nothing was kept")
    func widenedColumn() async throws {
        try await RelationalTransferTest.withFolder { folder in
            var text = "id,name\n"
            for id in 1...RelationalImportJob.scanLimit { text += "\(id),n\(id)\n" }
            text += "\(RelationalImportJob.scanLimit + 1),\(String(repeating: "w", count: 60))\n\(RelationalImportJob.scanLimit + 2),bad\n"
            let file = try RelationalTransferTest.file("names.csv", text, in: folder)
            let session = ScriptedMySQLTransferSession(dialect: MySQLTransferTestDialect()) { sql, _, _ in
                if sql.hasPrefix("INSERT INTO"), sql.contains("'bad'") { return [.message(MySQLTransferTest.error("Duplicate entry 'bad' for key 'names.name'"))] }
                if sql.hasPrefix("INSERT INTO") { return [Scripted.affected(sql.components(separatedBy: "), (").count)] }
                return [Scripted.affected(0)]
            }
            let target = RelationalObjectRef(database: "shop", schema: "", name: "names")
            let report = try await RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: target, createsTable: true)
                .run(session: session)
            #expect(report.documents == RelationalImportJob.scanLimit + 1 && report.failed == 1)
            #expect(report.issues == [TransferIssue(location: "row 10,003", message: "Duplicate entry 'bad' for key 'names.name'")])
            let sent = session.dedicatedSQL
            let alter = try #require(sent.firstIndex { $0.hasPrefix("ALTER TABLE `shop`.`names` MODIFY `name` varchar(100)") })
            #expect(sent[alter + 1] == "START TRANSACTION" && sent.last == "COMMIT")
        }
    }

    // MARK: Rows the server refuses

    static let customers = RelationalObjectRef(database: "shop", schema: "", name: "customers")

    /// A dialect whose catalog has `customers`: an `id` and a `name` (and a point, `place`, when asked).
    static func dialect(place: Bool = false, identity: Bool = false) -> MySQLTransferTestDialect {
        let dialect = MySQLTransferTestDialect()
        var columns = [MySQLTransferTest.column("id", "int", .integer, identity: identity), MySQLTransferTest.column("name", "varchar(40)", .text, position: 2)]
        if place { columns.append(MySQLTransferTest.column("place", "point", .spatial, position: 3)) }
        dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: customers, kind: .table), columns: columns))
        return dialect
    }

    /// A server that answers what an import asks about it, and INSERTs and LOAD DATA as `rows` answers (nil: every row
    /// kept): the statement, or the file’s rows.
    struct Server: Sendable {
        var localInfile = false
        var maxPacket = 64 << 20
        var sqlMode = "STRICT_TRANS_TABLES"
        /// The engine the server says has no transactions; nil for one that has them.
        var engine: String?
        /// `innodb_rollback_on_timeout`.
        var rollsBackOnTimeout = false
        var insert: @Sendable (String) -> [RelationalEvent]? = { _ in nil }
        var load: @Sendable ([[String?]]) -> [RelationalEvent] = { MySQLTransferTest.loaded($0.count) }

        func respond(_ sql: String, _ loaded: [UInt8]?, _ database: String) -> [RelationalEvent] {
            if sql.hasPrefix("SELECT @@GLOBAL.local_infile") {
                return MySQLTransferTest.facts(localInfile: localInfile, maxPacket: maxPacket, sqlMode: sqlMode, rollsBackOnTimeout: rollsBackOnTimeout)
            }
            if sql.contains("information_schema.ENGINES") { return Scripted.resultSet(["ENGINE"], engine.map { [[$0]] } ?? []) }
            if let loaded { return load(MySQLTransferTest.rows(ofLoadFile: loaded)) }
            if sql.hasPrefix("INSERT INTO") { return insert(sql) ?? [Scripted.affected(sql.components(separatedBy: "), (").count)] }
            return [Scripted.affected(0)]
        }
    }

    /// Imports a CSV of customers through the server, returning the report and the session.
    static func run(_ text: String, server: Server = Server(), dialect: MySQLTransferTestDialect = dialect(), method: RelationalImportMethod = .insert,
                    configure: (inout RelationalImportJob) -> Void = { _ in }) async throws -> (report: TransferReport, session: ScriptedMySQLTransferSession) {
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("customers.csv", text, in: folder)
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in server.respond(sql, loaded, database) }
            var job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: customers, method: method)
            configure(&job)
            return (try await job.run(session: session), session)
        }
    }

    @Test("With local_infile off, an import’s INSERT statements leave out only the rows the server refuses, each reported by its row of the file with the server’s words, and the report says why rows went in as INSERTs: catches a file lost to one bad row, or a row number of PuggleDB’s own statement in the report")
    func badRowsWithInserts() async throws {
        let server = Server(insert: { sql in
            sql.contains("'bad'") ? [.message(MySQLTransferTest.error("Data too long for column 'name' at row 2", number: 1406, state: "22001"))] : nil
        })
        for method in RelationalImportMethod.allCases {
            let (report, session) = try await Self.run("id,name\n1,Ann\n2,bad\n3,Cy\n4,Di\n5,bad\n", server: server, method: method)
            #expect(report.documents == 3 && report.failed == 2)
            #expect(report.issues == [TransferIssue(location: "row 3", message: "Data too long for column 'name'"),
                                      TransferIssue(location: "row 6", message: "Data too long for column 'name'")])
            #expect(report.notes == ["3 rows went in as INSERT statements: the server’s local_infile is OFF, so it takes no LOAD DATA LOCAL INFILE. "
                                     + "An administrator can turn it on with SET PERSIST local_infile = ON."])
            let sent = session.dedicatedSQL
            #expect(sent.last == "COMMIT" && !sent.contains { $0.hasPrefix("LOAD DATA") })
            // What the import asks about the server it asks once, not for every batch.
            #expect(sent.filter { $0.hasPrefix("SELECT @@GLOBAL.local_infile") }.count == 1)
        }
    }

    @Test("An import’s session is made strict when it isn’t, so the server refuses a value it would change; then a warning left by an INSERT (a trigger’s, say) is only noted, and a batch is one statement without a savepoint: catches a number cut to its column’s range without a word, or a batch three times as slow for nothing")
    func strictSession() async throws {
        let server = Server(sqlMode: "", insert: { sql in
            [Scripted.affected(sql.components(separatedBy: "), (").count), .message(MySQLTransferTest.warning("Checked by a trigger", number: 1642))]
        })
        let (report, session) = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n", server: server)
        #expect(report.documents == 3 && report.failed == 0 && report.notes.last == "The server noted: Checked by a trigger.")
        let sent = session.dedicatedSQL
        #expect(sent.contains(MySQLTransferSQL.refusingChangedValues) && !sent.contains { $0.contains("SAVEPOINT") })
        #expect(sent.filter { $0.hasPrefix("INSERT INTO") }.count == 1)
        // A session that’s strict already isn’t changed.
        let (_, strict) = try await Self.run("id,name\n1,Ann\n", server: Server(sqlMode: "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES"))
        #expect(!strict.dedicatedSQL.contains { $0.hasPrefix("SET SESSION sql_mode") })
    }

    @Test("A batch that takes several INSERT statements is undone as one when a later statement fails: catches rows of the first statement kept and then inserted again")
    func severalStatements() async throws {
        let server = Server(maxPacket: 4096, insert: { sql in
            sql.contains("'bad") ? [.message(MySQLTransferTest.error("Duplicate entry for key 'customers.name'"))] : nil
        })
        let long = String(repeating: "n", count: 1400)
        let (report, session) = try await Self.run("id,name\n1,\(long)\n2,\(long)\n3,\(long)\n4,bad\n", server: server)
        #expect(report.documents == 3 && report.issues.map(\.location) == ["row 5"])
        let sent = session.dedicatedSQL
        let savepoint = try #require(sent.firstIndex(of: "SAVEPOINT puggledb_load"))
        let first = try #require(sent.firstIndex { $0.hasPrefix("INSERT INTO") })
        #expect(savepoint < first && sent.contains("ROLLBACK TO SAVEPOINT puggledb_load"))
    }

    @Test("A row too big for max_allowed_packet is reported and never sent, and the rest go in: catches a connection the server drops for one big value")
    func tooBigForThePacket() async throws {
        let (report, session) = try await Self.run("id,name\n1,Ann\n2,\(String(repeating: "x", count: 5000))\n3,Cy\n", server: Server(maxPacket: 4096))
        #expect(report.documents == 2 && report.failed == 1 && report.issues.first?.location == "row 3")
        #expect(report.issues.first?.message.contains(", more than the server takes in one (max_allowed_packet is 4 KB).") == true, "\(report.issues)")
        #expect(session.dedicatedSQL.allSatisfy { $0.utf8.count < 4096 })
    }

    @Test("A table whose engine has no transactions gets each row in a statement of its own, in strict mode, so no row goes in twice when one is refused; the report says so: catches the rows before a bad one inserted again")
    func engineWithoutTransactions() async throws {
        let server = Server(localInfile: true, engine: "MyISAM", insert: { sql in
            sql.contains("'bad'") ? [.message(MySQLTransferTest.error("Duplicate entry 'bad' for key 'customers.name'"))] : nil
        })
        for method in RelationalImportMethod.allCases {
            let (report, session) = try await Self.run("id,name\n1,Ann\n2,bad\n3,Cy\n", server: server, method: method)
            #expect(report.documents == 2 && report.issues == [TransferIssue(location: "row 3", message: "Duplicate entry 'bad' for key 'customers.name'")])
            let sent = session.dedicatedSQL
            #expect(sent.filter { $0.hasPrefix("INSERT INTO") } == ["1, 'Ann'", "2, 'bad'", "3, 'Cy'"].map { "INSERT INTO `shop`.`customers` (`id`, `name`) VALUES (\($0))" })
            #expect(sent.contains(MySQLTransferSQL.refusingChangedValues) && !sent.contains { $0.hasPrefix("LOAD DATA") })
            #expect(report.notes == ["2 rows went in as INSERT statements: the table’s storage engine, MyISAM, has no transactions, so each row was a statement of "
                                     + "its own (a batch with a bad row couldn’t be undone)."])
        }
    }

    @Test("What stays when an import fails is told beforehand for a table whose engine has no transactions, and nothing for one that has them: catches a sheet that promises a transaction to a MyISAM table")
    func rowsStay() async throws {
        for (engine, told) in [("MyISAM", "the table’s storage engine, MyISAM, has no transactions"), (nil, nil)] as [(String?, String?)] {
            let server = Server(engine: engine)
            let session = ScriptedMySQLTransferSession(dialect: Self.dialect()) { sql, loaded, database in server.respond(sql, loaded, database) }
            #expect(await RelationalImportJob.rowsStayBecause(in: Self.customers, session: session) == told)
            #expect(session.dedicatedSQL.isEmpty, "read on a pooled connection")
        }
    }

    @Test("An import into a table without transactions whose transaction the server ends says that the rows before stay, not that nothing before was kept: catches rows said to be gone that are in the table")
    func engineWithoutTransactionsEnded() async throws {
        let server = Server(engine: "MyISAM", insert: { sql in sql.contains("'Bob'") ? [Scripted.affected(1), .transactionStatus(.idle)] : nil })
        let error = await #expect(throws: TransferError.self) { _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n", server: server) }
        #expect(error?.message == "The server ended the import’s transaction part way. The 2 rows that went in before it stay in the table, as the table’s storage engine, "
                + "MyISAM, has no transactions.", "\(error?.message ?? "")")
    }

    @Test("Columns a bulk load can’t write go in as INSERTs, and the report names the column: catches a spatial column that fails an import, or a report that can’t say why its rows weren’t loaded")
    func spatialColumn() async throws {
        let (report, session) = try await Self.run("id,name,place\n1,Ann,POINT(1 2)\n", server: Server(localInfile: true), dialect: Self.dialect(place: true), method: .bulkLoad)
        #expect(report.documents == 1 && !session.dedicatedSQL.contains { $0.hasPrefix("LOAD DATA") })
        #expect(report.notes == ["1 row went in as INSERT statements: “place” holds spatial values, which PuggleDB writes with INSERT statements rather than a bulk load."])
    }

    @Test("An AUTO_INCREMENT column the file fills keeps a 0, set once for the import’s own connection: catches an id of 0 renumbered, or sql_mode changed back and forth for every batch")
    func identity() async throws {
        let (report, session) = try await Self.run("id,name\n0,Zero\n1,Ann\n", dialect: Self.dialect(identity: true))
        #expect(report.documents == 2)
        #expect(session.dedicatedSQL.filter { $0.contains("NO_AUTO_VALUE_ON_ZERO") } == [MySQLTransferSQL.keepingZeroIdentityForGood])
    }

    @Test("Emptying the table first deletes its rows in the import’s own transaction, since MySQL commits a TRUNCATE: catches a failed import that leaves the table empty")
    func emptiesInTransaction() async throws {
        let (report, session) = try await Self.run("id,name\n1,Ann\n", configure: { $0.truncatesFirst = true })
        #expect(report.documents == 1)
        let sent = session.dedicatedSQL
        let delete = try #require(sent.firstIndex(of: "DELETE FROM `shop`.`customers`"))
        #expect(sent[delete - 1] == "START TRANSACTION" && sent.last == "COMMIT" && !sent.contains { $0.hasPrefix("TRUNCATE") })
        // A server that ends the transaction at a row (a deadlock) undoes the DELETE with it.
        let deadlock = Server(insert: { _ in
            [.message(MySQLTransferTest.error("Deadlock found when trying to get lock; try restarting transaction", number: 1213, state: "40001")), .transactionStatus(.idle)]
        })
        await #expect(throws: TransferError.self) {
            _ = try await Self.run("id,name\n1,Ann\n", server: deadlock, configure: { $0.truncatesFirst = true })
        }
    }

    @Test("Several files’ rows are noted together in their report, and a file that couldn’t be imported not at all: catches a report of twelve files with twelve sentences, or rows counted that weren’t kept")
    func severalFiles() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let places = RelationalObjectRef(database: "shop", schema: "", name: "places")
            let dialect = Self.dialect()
            dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: places, kind: .table), columns: [
                MySQLTransferTest.column("id", "int", .integer), MySQLTransferTest.column("place", "point", .spatial, position: 2),
            ]))
            let server = Server(localInfile: true)
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in server.respond(sql, loaded, database) }
            let format = RelationalImportFormat.csv(delimiter: ",", hasHeader: true, nullText: "")
            let first = try RelationalTransferTest.file("a.csv", "id,name\n1,Ann\n2,Bob\n", in: folder)
            let second = try RelationalTransferTest.file("b.csv", "id,name\n3,Cy\n", in: folder)
            let third = try RelationalTransferTest.file("places.csv", "id,place\n1,POINT(1 2)\n2,POINT(3 4)\n", in: folder)
            let missing = folder.appendingPathComponent("gone.csv")
            let jobs = [("a.csv", first, Self.customers), ("b.csv", second, Self.customers), ("places.csv", third, places), ("gone.csv", missing, Self.customers)].map {
                (name: $0.0, job: RelationalImportJob(file: $0.1, format: format, target: $0.2, method: .bulkLoad))
            }
            let report = try await RelationalImportJob.run(jobs, session: session)
            #expect(report.documents == 5 && report.parts.map(\.documents) == [2, 1, 2, 0])
            #expect(report.notes == ["3 rows went in with LOAD DATA LOCAL INFILE, and 2 as INSERT statements: “place” holds spatial values, which PuggleDB writes with "
                                     + "INSERT statements rather than a bulk load."])
            // One file alone notes its own, once.
            let alone = try await RelationalImportJob.run(Array(jobs.prefix(1)), session: session)
            #expect(alone.notes == ["2 rows went in with LOAD DATA LOCAL INFILE, which the server and the connection allow."])
        }
    }

    @Test("Issues are listed in the file’s order, whether PuggleDB found them before sending a row or the server refused it: catches row 7 reported before row 4")
    func issuesInOrder() async throws {
        let server = Server(insert: { sql in sql.contains("'bad'") ? [.message(MySQLTransferTest.error("Duplicate entry 'bad' for key 'customers.name'"))] : nil })
        let (report, _) = try await Self.run("id,name\n1,Ann\n2,bad\nthree,Cy\n4,bad\nfive,Ed\n6,Flo\n", server: server)
        #expect(report.issues.map(\.location) == ["row 3", "row 4", "row 5", "row 6"] && report.failed == 4 && report.documents == 2)
    }

    // MARK: Files that refer to one another, and deadlocks

    @Test("Files going into tables that refer to others’ wait for those, however large they are; tables that refer to one another in a circle, or to themselves, don’t wait: catches a row refused for one of another file still on its way, or files that wait for each other for good")
    func relatedTables() async throws {
        let owners = RelationalObjectRef(database: "shop", schema: "", name: "owners")
        let pets = RelationalObjectRef(database: "shop", schema: "", name: "pets")
        let visits = RelationalObjectRef(database: "shop", schema: "", name: "visits")
        let keys: [[String?]] = [["shop", "pets", "shop", "owners"], ["shop", "pets", "shop", "pets"], ["shop", "visits", "shop", "pets"], ["shop", "visits", "other", "vets"]]
        let session = ScriptedMySQLTransferSession { sql, _, _ in
            sql.contains("KEY_COLUMN_USAGE") ? Scripted.resultSet(["TABLE_SCHEMA", "TABLE_NAME", "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME"], keys) : [Scripted.affected(0)]
        }
        #expect(await RelationalImportJob.precedents(of: [visits, pets, owners, visits], session: session) == [pets: [owners], visits: [pets]])
        #expect(await RelationalImportJob.precedents(of: [visits, owners], session: session).isEmpty)
        #expect(await RelationalImportJob.precedents(of: [pets], session: session).isEmpty)
        // Two tables whose names differ only in how an accent is written are two: a file waits only for the one its table refers to.
        let composed = RelationalObjectRef(database: "shop", schema: "", name: "caf\u{E9}")
        let decomposed = RelationalObjectRef(database: "shop", schema: "", name: "cafe\u{301}")
        let menus = RelationalObjectRef(database: "shop", schema: "", name: "menus")
        let twinKeys: [[String?]] = [["shop", "menus", "shop", "cafe\u{301}"]]
        let twins = ScriptedMySQLTransferSession { sql, _, _ in
            sql.contains("KEY_COLUMN_USAGE") ? Scripted.resultSet(["TABLE_SCHEMA", "TABLE_NAME", "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME"], twinKeys) : [Scripted.affected(0)]
        }
        let waits = await RelationalImportJob.precedents(of: [composed, menus, decomposed], session: twins)
        #expect(waits.count == 1 && waits[menus]?.count == 1 && waits[menus]?.first.map { ScalarName.same($0.name, decomposed.name) } == true, "\(waits)")
        // A table whose rows refer to both waits for both: its file starts once both twins' files are in.
        let bothKeys: [[String?]] = [["shop", "menus", "shop", "caf\u{E9}"], ["shop", "menus", "shop", "cafe\u{301}"]]
        let both = ScriptedMySQLTransferSession { sql, _, _ in
            sql.contains("KEY_COLUMN_USAGE") ? Scripted.resultSet(["TABLE_SCHEMA", "TABLE_NAME", "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME"], bothKeys) : [Scripted.affected(0)]
        }
        let bothWaits = await RelationalImportJob.precedents(of: [composed, menus, decomposed], session: both)
        #expect(bothWaits[menus]?.count == 2, "\(bothWaits)")
        let twinJobs = [composed, menus, decomposed].map { table in
            (name: table.name + ".csv", job: RelationalImportJob(file: URL(fileURLWithPath: "/" + table.name + ".csv"), format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: table))
        }
        let twinItems = RelationalImportJob.scheduleItems(twinJobs, precedents: bothWaits, together: [:])
        #expect(twinItems.map(\.after) == [[], [ScalarName("shop.caf\u{E9}"), ScalarName("shop.cafe\u{301}")], []] && twinItems[1].after.count == 2,
                "\(twinItems.map(\.after))")
        for first in [0, 2] {
            var twinSchedule = ImportSchedule(items: twinItems, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 20))
            #expect(twinSchedule.nextToStart() == 0 && twinSchedule.nextToStart() == 2 && twinSchedule.nextToStart() == nil)
            twinSchedule.finished(first, readied: true)
            #expect(twinSchedule.nextToStart() == nil && twinSchedule.waiting(for: 1) == 2 - first, "after \(first)")
            twinSchedule.finished(2 - first, readied: true)
            #expect(twinSchedule.waiting(for: 1) == nil && twinSchedule.nextToStart() == 1, "after \(first)")
        }

        func item(_ name: String, _ bytes: Int64, _ target: String, after: [String] = [], prepares: Bool = false) -> ParallelImport.Item {
            ParallelImport.Item(name: name, bytes: bytes, target: target, preparesTarget: prepares, after: Set(after.map { ScalarName($0) }))
        }
        var schedule = ImportSchedule(items: [item("visits", 300, "visits", after: ["pets"]), item("pets 1", 200, "pets", after: ["owners", "pets"]),
                                              item("pets 2", 100, "pets", after: ["owners"]), item("owners", 10, "owners"), item("other", 1, "other", after: ["elsewhere"])],
                                      concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 20))
        #expect(schedule.nextToStart() == 3 && schedule.nextToStart() == 4 && schedule.nextToStart() == nil)
        #expect(schedule.waiting(for: 0) == 1 && schedule.waiting(for: 1) == 3)
        schedule.finished(3, readied: false)
        #expect(schedule.nextToStart() == 1 && schedule.nextToStart() == 2 && schedule.nextToStart() == nil)
        schedule.finished(1, readied: true)
        #expect(schedule.nextToStart() == nil && schedule.waiting(for: 0) == 2)
        schedule.finished(2, readied: true)
        #expect(schedule.nextToStart() == 0)

        var circle = ImportSchedule(items: [item("a", 3, "a", after: ["b"]), item("b", 2, "b", after: ["c"]), item("c", 1, "c", after: ["a"])],
                                    concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 20))
        #expect(circle.nextToStart() == 0 && circle.nextToStart() == 1 && circle.nextToStart() == 2)

        // A file that never runs (its table’s first file failed to make it, or it was cancelled) holds no one up.
        var left = ImportSchedule(items: [item("makes", 5, "t", prepares: true), item("adds", 4, "t"), item("refers", 3, "u", after: ["t"])],
                                  concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 20))
        #expect(left.nextToStart() == 0 && left.nextToStart() == nil)
        left.finished(0, readied: false)
        #expect(left.blocked().map(\.index) == [1] && left.nextToStart() == 2)
    }

    /// Owners, their pets (which refer to their mothers too) and the pets’ visits, every table holding rows, on a server that
    /// refuses (1451) to delete a row while another row refers to it, as its foreign keys have it.
    private struct Related {
        let session: ScriptedMySQLTransferSession
        /// How many rows of each table refer to rows of its own (pets to their mothers).
        private let generations: LockedValue<[String: Int]>
        var holding: Set<String> { Set(generations.value.filter { $0.value > 0 }.keys) }

        /// `owners`’, `pets`’ and `visits`’ rows in generations: rows of one refer to the generation before it, within a table.
        init(pets: Int = 1, circle: Bool = false, refusing: @escaping @Sendable (String) -> [RelationalEvent]? = { _ in nil }) {
            let dialect = MySQLTransferTestDialect()
            let id = MySQLTransferTest.column("id", "int", .integer)
            for name in ["owners", "pets", "visits", "notes"] {
                dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "", name: name), kind: .table), columns: [id]))
            }
            let keys: [[String?]] = [["shop", "pets", "shop", "owners"], ["shop", "pets", "shop", "pets"], ["shop", "visits", "shop", "pets"]]
                + (circle ? [["shop", "owners", "shop", "pets"]] : [])
            let generations = LockedValue(["owners": 1, "pets": pets, "visits": 1, "notes": 1])
            self.generations = generations
            let server = Server()
            session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in
                if sql.hasPrefix("SELECT DISTINCT TABLE_SCHEMA") { return Scripted.resultSet(["TABLE_SCHEMA", "TABLE_NAME", "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME"], keys) }
                if sql.contains("REFERENCED_TABLE_NAME = TABLE_NAME") { return Scripted.resultSet(["1"], sql.contains("TABLE_NAME = 'pets'") ? [["1"]] : []) }
                if sql.contains("information_schema.STATISTICS") { return Scripted.resultSet(["COLUMN_NAME"], [["id"]]) }
                if sql.contains("information_schema.INNODB_FOREIGN") {
                    return Scripted.resultSet(["ID", "FOR_NAME", "REF_NAME"], keys.map { ["shop/\($0[1]!)_\($0[3]!)", "shop/\($0[1]!)", "shop/\($0[3]!)"] })
                }
                if let events = refusing(sql) { return events }
                guard sql.hasPrefix("DELETE") else { return server.respond(sql, loaded, database) }
                let table = sql.components(separatedBy: "`shop`.`").last.map { String($0.prefix { $0 != "`" }) } ?? ""
                return generations.withLock { generations in
                    let referring = ["owners": "pets", "pets": "visits"][table]
                    let isReferredTo = referring.map { generations[$0, default: 0] > 0 } ?? false
                    if sql.hasPrefix("DELETE IGNORE"), !isReferredTo {
                        // Rows no other row refers to: the last generation.
                        let left = generations[table, default: 0]
                        generations[table] = max(left - 1, 0)
                        return [Scripted.affected(left > 0 ? 1 : 0)]
                    }
                    guard !isReferredTo, generations[table, default: 0] < 2 else {
                        return [.message(MySQLTransferTest.error("Cannot delete or update a parent row: a foreign key constraint fails", number: 1451))]
                    }
                    generations[table] = 0
                    return [Scripted.affected(1)]
                }
            }
        }

        /// Imports files of one row, each into the table it’s named for, emptied first.
        func run(_ tables: [String]) async throws -> TransferReport {
            try await RelationalTransferTest.withFolder { folder in
                let jobs = try tables.enumerated().map { index, table in
                    (name: "\(table) \(index).csv", job: RelationalImportJob(file: try RelationalTransferTest.file("\(table) \(index).csv", "id\n\(index)\n", in: folder),
                                                                            format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                                                            target: RelationalObjectRef(database: "shop", schema: "", name: table), truncatesFirst: true))
                }
                return try await RelationalImportJob.run(jobs, session: session)
            }
        }

        /// What each import’s connection deleted, in the order they were opened.
        var deletes: [[String]] { session.connections.filter(\.isDedicated).map { $0.connection.sentSQL.filter { $0.hasPrefix("DELETE") } } }
    }

    @Test("Several files into tables that refer to one another, emptied first: the first of the files whose table refers to none of the others empties them all in its transaction, those that refer to others before them, and the others wait for it and only add: catches a table’s rows that can’t be deleted for those that refer to them (1451)")
    func emptiesRelatedTables() async throws {
        let related = Related()
        let report = try await related.run(["visits", "pets", "owners", "notes", "owners"])
        #expect(report.documents == 5 && report.failed == 0, "\(report.issues)")
        #expect(report.parts.compactMap(\.problem).isEmpty)
        let emptying = ["visits", "pets", "owners"].map { "DELETE FROM `shop`.`\($0)`" }
        #expect(related.deletes.contains(emptying) && related.deletes.filter { !$0.isEmpty }.count == 2, "\(related.deletes)")
        let first = try #require(related.session.connections.map(\.connection.sentSQL).first { $0.contains(emptying[0]) })
        let begin = try #require(first.firstIndex(of: "START TRANSACTION"))
        #expect(Array(first[(begin + 1)...].prefix(3)) == emptying && first.last == "COMMIT" && first.contains { $0.hasPrefix("INSERT INTO `shop`.`owners`") })
        #expect(related.holding.isEmpty)
    }

    @Test("When the file that empties tables referring to one another can’t be imported, nothing is emptied and the others aren’t imported, saying so; tables they don’t refer to go on: catches rows emptied whose new ones never come")
    func emptyingRelatedTablesFails() async throws {
        let related = Related { sql in
            sql == "DELETE FROM `shop`.`owners`" ? [.message(MySQLTransferTest.error("Cannot delete or update a parent row: a foreign key constraint fails (`shop`.`bills`)", number: 1451))] : nil
        }
        let report = try await related.run(["visits", "pets", "owners", "notes"])
        #expect(report.documents == 1 && report.parts.map(\.documents) == [0, 0, 0, 1])
        #expect(report.parts.map(\.problem) == [
            "It wasn’t imported, as owners 2.csv, which empties or makes shop.visits first, couldn’t be.",
            "It wasn’t imported, as owners 2.csv, which empties or makes shop.pets first, couldn’t be.",
            "Cannot delete or update a parent row: a foreign key constraint fails (`shop`.`bills`)", nil,
        ], "\(report.parts.map(\.problem))")
        let sent = related.session.connections.map(\.connection.sentSQL).first { $0.contains("DELETE FROM `shop`.`owners`") } ?? []
        #expect(sent.contains("ROLLBACK") && !sent.contains("COMMIT"), "\(sent)")
    }

    @Test("A table whose rows refer to its own is emptied a generation at a time, rows nothing refers to first, with the foreign keys checked; what’s left then is refused in the server’s words: catches “Empty the table first” that can’t empty a tree (1451)")
    func emptiesTree() async throws {
        let tree = Related(pets: 3)
        let report = try await tree.run(["visits", "pets", "owners"])
        #expect(report.documents == 3 && report.failed == 0, "\(report.issues)")
        let leaves = "DELETE IGNORE FROM `shop`.`pets` ORDER BY `id` DESC"
        #expect(tree.deletes.contains(["DELETE FROM `shop`.`visits`", "DELETE FROM `shop`.`pets`", leaves, leaves, leaves, leaves, "DELETE FROM `shop`.`pets`", "DELETE FROM `shop`.`owners`"]),
                "\(tree.deletes)")
        // Owners have a favorite pet too, and none of them is told: the pets go first, then their owners.
        let circle = Related(circle: true)
        #expect(try await circle.run(["owners", "visits", "pets"]).documents == 3 && circle.holding == ["notes"], "\(circle.deletes)")
        // A table another refers to isn’t emptied row by row, nor unchecked.
        let alone = Related()
        let error = await #expect(throws: (any Error).self) { _ = try await alone.run(["owners"]) }
        #expect(error?.localizedDescription == "shop.owners can’t be emptied first: shop.pets refers to it (key pets_owners), and the import doesn’t empty shop.pets.")
        #expect(alone.deletes == [["DELETE FROM `shop`.`owners`"]], "\(alone.deletes)")
    }

    /// Tables of one row each, every key with a row that refers along it (a row may refer to itself), on a server that
    /// refuses to delete a row while a row refers to it and the foreign keys are checked: 1451, or 1217 when the account
    /// can’t see the table that refers. It tells an account with PROCESS every key, as `INNODB_FOREIGN` does; one without
    /// sees only the keys of the tables it may see. Tables are told apart scalar by scalar, as MySQL does.
    private struct Referring {
        let session: ScriptedMySQLTransferSession
        private let rows: LockedValue<Set<ScalarName>>
        /// The tables that still hold their row.
        var holding: Set<String> { Set(rows.value.map(\.text)) }
        /// The same, two whose names differ only in how an accent is written being two.
        var holdingByScalars: Set<ScalarName> { rows.value }
        /// A foreign key of `from` that refers to `to`.
        typealias Key = (name: String, from: String, to: String)

        /// `failsUnchecked`: a table whose DELETE fails while the keys are unchecked (for a trigger, say).
        init(_ keys: [Key], seesEveryKey: Bool = true, hidden: Set<String> = [], failsUnchecked: String? = nil) {
            let dialect = MySQLTransferTestDialect()
            let id = MySQLTransferTest.column("id", "int", .integer)
            let tables = Set(keys.flatMap { [$0.from, $0.to] }.map { ScalarName($0) })
            for name in tables.map(\.text).sorted() {
                dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "", name: name), kind: .table), columns: [id]))
            }
            let rows = LockedValue(tables)
            self.rows = rows
            let checked = LockedValue(true)
            let server = Server()
            session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in
                if sql.hasPrefix("SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME, REFERENCED_TABLE_SCHEMA") {
                    return Scripted.resultSet(["TABLE_SCHEMA", "TABLE_NAME", "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME"], keys.map { ["shop", $0.from, "shop", $0.to] })
                }
                if sql.contains("REFERENCED_TABLE_NAME = TABLE_NAME") {
                    let toItself = keys.contains { ScalarName.same($0.from, $0.to) && sql.utf8.firstRange(of: Array("TABLE_NAME = '\($0.from)'".utf8)) != nil }
                    return Scripted.resultSet(["1"], toItself ? [["1"]] : [])
                }
                if sql.contains("information_schema.STATISTICS") { return Scripted.resultSet(["COLUMN_NAME"], [["id"]]) }
                if sql.contains("information_schema.INNODB_FOREIGN") {
                    guard seesEveryKey else {
                        return [.message(MySQLTransferTest.error("Access denied; you need (at least one of) the PROCESS privilege(s) for this operation", number: 1227, state: "42000"))]
                    }
                    return Scripted.resultSet(["ID", "FOR_NAME", "REF_NAME"], keys.map { ["shop/\($0.name)", "shop/\($0.from)", "shop/\($0.to)"] })
                }
                if sql.contains("CONSTRAINT_NAME") {
                    return Scripted.resultSet(["TABLE_SCHEMA", "TABLE_NAME", "CONSTRAINT_NAME", "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME"],
                                              keys.filter { !hidden.contains($0.from) }.map { ["shop", $0.from, $0.name, "shop", $0.to] })
                }
                if sql.hasPrefix("SET foreign_key_checks = ") {
                    checked.set(sql.hasSuffix("1"))
                    return [Scripted.affected(0)]
                }
                guard sql.hasPrefix("DELETE") else { return server.respond(sql, loaded, database) }
                let table = sql.components(separatedBy: "`shop`.`").last.map { String($0.prefix { $0 != "`" }) } ?? ""
                return rows.withLock { rows in
                    let isChecked = checked.value
                    if !isChecked, failsUnchecked.map({ ScalarName.same($0, table) }) == true {
                        return [.message(MySQLTransferTest.error("People stay on Sundays", number: 1644, state: "45000"))]
                    }
                    let referring = keys.filter { ScalarName.same($0.to, table) && rows.contains(ScalarName($0.from)) }
                    if isChecked, !referring.isEmpty {
                        if sql.hasPrefix("DELETE IGNORE") { return [Scripted.affected(0)] }
                        let seen = referring.contains { !hidden.contains($0.from) }
                        return [.message(MySQLTransferTest.error("Cannot delete or update a parent row: a foreign key constraint fails", number: seen ? 1451 : 1217))]
                    }
                    return [Scripted.affected(rows.remove(ScalarName(table)) == nil ? 0 : 1)]
                }
            }
        }

        /// Imports files of one row, each into the table it’s named for, emptied first.
        func run(_ tables: [String]) async throws -> TransferReport {
            try await RelationalTransferTest.withFolder { folder in
                let jobs = try tables.enumerated().map { index, table in
                    (name: "\(table) \(index).csv", job: RelationalImportJob(file: try RelationalTransferTest.file("\(table) \(index).csv", "id\n\(index)\n", in: folder),
                                                                            format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                                                            target: RelationalObjectRef(database: "shop", schema: "", name: table), truncatesFirst: true))
                }
                return try await RelationalImportJob.run(jobs, session: session)
            }
        }

        /// What the connection that emptied the tables sent.
        var emptying: [String] {
            session.connections.filter(\.isDedicated).map(\.connection.sentSQL).first { $0.contains { $0.hasPrefix("DELETE") } } ?? []
        }

        /// What it sent while the foreign keys were unchecked.
        var unchecked: [String] {
            let sent = emptying
            guard let off = sent.firstIndex(of: "SET foreign_key_checks = 0") else { return [] }
            return Array(sent[(off + 1)...].prefix { !$0.hasPrefix("SET foreign_key_checks") })
        }
    }

    @Test("Rows that refer to themselves, or tables whose rows refer to one another in a circle, which MySQL deletes only with the foreign keys unchecked, are deleted so, around just those DELETEs, when every key that refers to the tables is one of theirs; the import’s rows go in checked: catches “Empty the table first” refused (1451) for a row that is its own manager, or for departments and their managers")
    func emptiesCircles() async throws {
        let staff = Referring([("staff_boss", "staff", "staff")])
        let report = try await staff.run(["staff"])
        #expect(report.documents == 1 && report.failed == 0 && staff.holding.isEmpty, "\(report.issues)")
        #expect(staff.unchecked == ["DELETE FROM `shop`.`staff`"], "\(staff.emptying)")
        let sent = staff.emptying
        let on = try #require(sent.firstIndex(of: "SET foreign_key_checks = 1"))
        #expect(sent.firstIndex { $0.hasPrefix("INSERT INTO") }.map { $0 > on } == true && sent.last == "COMMIT", "\(sent)")
        // Departments and their managers, a file each.
        let circle = Referring([("departments_manager", "departments", "people"), ("people_department", "people", "departments")])
        let both = try await circle.run(["people", "departments"])
        #expect(both.documents == 2 && both.failed == 0 && circle.holding.isEmpty, "\(both.issues) \(both.parts.compactMap(\.problem))")
        #expect(Set(circle.unchecked) == ["DELETE FROM `shop`.`departments`", "DELETE FROM `shop`.`people`"] && circle.unchecked.count == 2, "\(circle.emptying)")
        // A table they refer to, emptied with them, goes with them.
        let more = Referring([("staff_boss", "staff", "staff"), ("staff_desk", "staff", "desks")])
        #expect(try await more.run(["staff", "desks"]).documents == 2 && more.holding.isEmpty, "\(more.emptying)")
        #expect(Set(more.unchecked) == ["DELETE FROM `shop`.`staff`", "DELETE FROM `shop`.`desks`"] && more.unchecked.count == 2, "\(more.emptying)")
    }

    @Test("Rows that can only go with the foreign keys unchecked stay when a table the import doesn’t empty refers to theirs, or the account can’t see every key that refers to them: the import is refused naming the table and the key, or saying what it would need, and a DELETE that fails unchecked puts the checks back: catches another table’s rows left pointing at nothing")
    func refusesUnchecked() async throws {
        let keys: [Referring.Key] = [("staff_boss", "staff", "staff"), ("bills_staff", "bills", "staff")]
        let outside = Referring(keys)
        let error = await #expect(throws: (any Error).self) { _ = try await outside.run(["staff"]) }
        #expect(error?.localizedDescription == "shop.staff can’t be emptied first: shop.bills refers to it (key bills_staff), and the import doesn’t empty shop.bills.")
        #expect(outside.holding == ["staff", "bills"] && !outside.session.sentSQL.contains { $0.hasPrefix("SET foreign_key_checks") }, "\(outside.emptying)")
        // An account without PROCESS names a key it sees; one it can’t see might be there.
        let seen = Referring(keys, seesEveryKey: false)
        let seenError = await #expect(throws: (any Error).self) { _ = try await seen.run(["staff"]) }
        #expect(seenError?.localizedDescription == "shop.staff can’t be emptied first: shop.bills refers to it (key bills_staff), and the import doesn’t empty shop.bills.")
        let accounts: [(keys: [Referring.Key], hidden: Set<String>)] = [(keys, ["bills"]), ([keys[0]], [])]
        for (keys, hidden) in accounts {
            let unseen = Referring(keys, seesEveryKey: false, hidden: hidden)
            let error = await #expect(throws: (any Error).self) { _ = try await unseen.run(["staff"]) }
            #expect(error?.localizedDescription == "shop.staff can’t be emptied first: its rows can only go with the foreign keys unchecked, "
                + "and only an account with the PROCESS privilege can see that no other table refers to it.", "\(hidden)")
            #expect(unseen.holding.contains("staff") && !unseen.session.sentSQL.contains { $0.hasPrefix("SET foreign_key_checks") })
        }
        // A DELETE that fails with the keys unchecked: they’re checked again, and nothing is emptied.
        let failing = Referring([("departments_manager", "departments", "people"), ("people_department", "people", "departments")], failsUnchecked: "people")
        let failure = await #expect(throws: (any Error).self) { _ = try await failing.run(["people", "departments"]) }
        #expect(failure?.localizedDescription == "People stay on Sundays")
        let sent = failing.emptying
        let off = try #require(sent.firstIndex(of: "SET foreign_key_checks = 0"))
        #expect(sent[off...].contains("SET foreign_key_checks = 1") && sent.contains("ROLLBACK") && !sent.contains("COMMIT"), "\(sent)")
    }

    @Test("A table the import doesn’t empty, whose name differs from the emptied one’s only in how an accent is written, stops the import when its key refers to it, as any other table would, to an account that sees every key and to one that sees only some: catches its rows left pointing at nothing, taken for the import’s own")
    func refusesUncheckedForTwin() async throws {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let keys: [Referring.Key] = [("cafe_boss", composed, composed), ("other_boss", decomposed, composed)]
        let message = "shop.\(composed) can’t be emptied first: shop.\(decomposed) refers to it (key other_boss), and the import doesn’t empty shop.\(decomposed)."
        for seesEveryKey in [true, false] {
            let twins = Referring(keys, seesEveryKey: seesEveryKey)
            let error = await #expect(throws: (any Error).self) { _ = try await twins.run([composed]) }
            #expect(error.map { Array($0.localizedDescription.utf8) } == Array(message.utf8), "\(seesEveryKey): \(error?.localizedDescription.debugDescription ?? "none")")
            #expect(twins.holdingByScalars == [ScalarName(composed), ScalarName(decomposed)] && !twins.session.sentSQL.contains { $0.hasPrefix("SET foreign_key_checks") },
                    "\(seesEveryKey): \(twins.emptying)")
        }
    }

    @Test("Tables emptied together come with those that refer to others first, the last referring to none of the rest, even through a table that isn’t emptied; a circle or a table that refers to none is left as it is: catches files that wait for one another for good")
    func emptiedTogether() {
        func table(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "", name: name) }
        let (owners, pets, visits, vets, notes) = (table("owners"), table("pets"), table("visits"), table("vets"), table("notes"))
        let keys: [RelationalObjectRef: Set<RelationalObjectRef>] = [pets: [owners], visits: [pets, vets]]
        let together = RelationalImportJob.emptiedTogether([visits, notes, vets, pets, owners, pets], precedents: keys)
        #expect(Set(together.keys) == [owners, pets, visits, vets] && Set(together.values).count == 1)
        let order = together[pets] ?? []
        #expect(order.first == visits && order.count == 4 && order.firstIndex(of: pets)! < order.firstIndex(of: owners)!, "\(order.map(\.name))")
        #expect(RelationalImportJob.emptiedTogether([visits, owners, notes], precedents: keys).isEmpty)
        // Owners refer to vets, which refer to clinics: the pets and the vets are emptied together (the visits refer to both), and the
        // owners, between them, aren’t.
        let clinics = table("clinics")
        let through: [RelationalObjectRef: Set<RelationalObjectRef>] = [visits: [pets, vets], pets: [owners], owners: [vets], vets: [clinics]]
        #expect(RelationalImportJob.emptiedTogether([pets, visits, vets], precedents: through)[visits] == [visits, pets, vets])
        let circle: [RelationalObjectRef: Set<RelationalObjectRef>] = [owners: [pets], pets: [owners]]
        #expect(Set(RelationalImportJob.emptiedTogether([owners, pets], precedents: circle)[owners] ?? []) == [owners, pets])

        // The item that prepares the others’ targets starts first; the others wait for it, then for what they come after.
        func item(_ name: String, after: [String] = [], by: String?) -> ParallelImport.Item {
            ParallelImport.Item(name: name, bytes: 1, target: name, preparesTarget: true, after: Set(after.map { ScalarName($0) }), preparedBy: by)
        }
        var schedule = ImportSchedule(items: [item("visits", after: ["pets", "vets"], by: "vets"), item("pets", after: ["owners"], by: "vets"), item("owners", after: ["vets"], by: nil),
                                              item("vets", by: "vets")], concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 20))
        #expect(schedule.isFirstOfTarget(3) && !schedule.isFirstOfTarget(0) && !schedule.isFirstOfTarget(1) && schedule.isFirstOfTarget(2))
        #expect(schedule.nextToStart() == 3 && schedule.nextToStart() == nil && schedule.waiting(for: 0) == 3 && schedule.waiting(for: 1) == 3)
        schedule.finished(3, readied: true)
        #expect(schedule.nextToStart() == 2 && schedule.nextToStart() == nil)
        schedule.finished(2, readied: true)
        #expect(schedule.nextToStart() == 1 && schedule.nextToStart() == nil)
        schedule.finished(1, readied: true)
        #expect(schedule.nextToStart() == 0)
    }

    @Test("An import whose transaction the server ends to break a deadlock starts over, keeping nothing twice, and says so; one that goes on deadlocking fails with the server’s words, whether or not the connection says the transaction is gone (an error packet doesn’t): catches a file lost to a deadlock with another file’s import, or the rows before it lost and counted as in")
    func deadlocks() async throws {
        let refusal = RelationalEvent.message(MySQLTransferTest.error("Deadlock found when trying to get lock; try restarting transaction", number: 1213, state: "40001"))
        for deadlock in [[refusal], [refusal, .transactionStatus(.idle)]] {
            // The second batch deadlocks, once.
            let failures = LockedValue(1)
            let once = Server(insert: { sql in
                guard sql.contains("'Bob'") else { return nil }
                return failures.withLock { left in
                    defer { left -= 1 }
                    return left > 0 ? deadlock : nil
                }
            })
            let (report, session) = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n", server: once, configure: { $0.batchSize = 1 })
            #expect(report.documents == 3 && report.failed == 0)
            #expect(report.notes.last == "The server ended an import’s transaction to break a deadlock, so the import started over.")
            #expect(session.connections.filter(\.isDedicated).count == 2 && session.dedicatedSQL.filter { $0 == "COMMIT" }.count == 1)
            let always = Server(insert: { sql in sql.contains("'Bob'") ? deadlock : nil })
            let error = await #expect(throws: TransferError.self) {
                _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n", server: always, configure: { $0.batchSize = 1 })
            }
            #expect(error?.message.hasPrefix("The server ended the import’s transaction when a row failed, so nothing was imported: Deadlock found") == true, "\(error?.message ?? "")")
        }
    }

    @Test("A lock wait that times out stops the import there, with the server’s words and where to find the session holding the lock, whether its rows go in with LOAD DATA or as INSERTs, into a table with transactions or without, whatever innodb_rollback_on_timeout says: catches a locked batch sent again in halves or a row at a time, each part waiting the timeout again, and reported as refused rows")
    func lockTimeouts() async throws {
        let timeout = [RelationalEvent.message(MySQLTransferTest.error("Lock wait timeout exceeded; try restarting transaction", number: 1205, state: "HY000"))]
        let cases: [(method: RelationalImportMethod, engine: String?, rollsBack: Bool)] = [(.insert, nil, false), (.insert, nil, true), (.bulkLoad, nil, false),
                                                                                           (.insert, "MyISAM", false)]
        for (method, engine, rollsBack) in cases {
            let server = Server(localInfile: true, engine: engine, rollsBackOnTimeout: rollsBack, insert: { $0.contains("'Bob'") ? timeout : nil },
                                load: { rows in rows.contains { $0.contains("Bob") } ? timeout : MySQLTransferTest.loaded(rows.count) })
            let session = ScriptedMySQLTransferSession(dialect: Self.dialect()) { sql, loaded, database in server.respond(sql, loaded, database) }
            let error = await #expect(throws: TransferError.self) {
                try await RelationalTransferTest.withFolder { folder in
                    let file = try RelationalTransferTest.file("customers.csv", "id,name\n1,Ann\n2,Bob\n3,Cy\n", in: folder)
                    _ = try await RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: Self.customers, method: method)
                        .run(session: session)
                }
            }
            let stays = engine == nil ? "" : " The row that went in before it stays in the table, as the table’s storage engine, MyISAM, has no transactions."
            #expect(error?.message == "The import stopped, as another session held a lock it needed for longer than the server waits: Lock wait timeout exceeded; try "
                    + "restarting transaction. Connection ▸ Locks shows which session it is: most often a transaction left open in a console. End its "
                    + "transaction, or stop it there, then import again." + stays, "\(error?.message ?? "")")
            // The batch is sent once (a MyISAM table’s rows a statement each: Ann’s, then Bob’s), and nothing is committed.
            let sent = session.dedicatedSQL
            #expect(sent.filter { $0.hasPrefix("INSERT INTO") || $0.hasPrefix("LOAD DATA") }.count == (engine == nil ? 1 : 2), "\(method) \(sent)")
            #expect(!sent.contains("COMMIT"))
        }
    }
}

/// The sentences a MySQL import’s report and its task’s run show about how its rows went in.
@Suite("MySQL load notes", .timeLimit(.minutes(1)))
struct MySQLLoadNotesTests {
    typealias Rows = MySQLBulkLoader.ImportedRows

    @Test("The sentences say which way rows went in and why, for one import or several together, then what the server noted, and say nothing when nothing went in: catches a run that can’t tell LOAD DATA from INSERTs, or an Aurora server told to SET PERSIST")
    func sentences() {
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 1200, inserted: 0)]) == ["1,200 rows went in with LOAD DATA LOCAL INFILE, which the server and the connection allow."])
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 0, inserted: 1, reasons: [.chosen])]) == ["1 row went in as INSERT statements: the import was set to use them."])
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 0, inserted: 4, reasons: [.localFilesOff], isManagedByAWS: true)])
            == ["4 rows went in as INSERT statements: the server’s local_infile is OFF, so it takes no LOAD DATA LOCAL INFILE. "
                + "It’s turned on in the instance’s DB parameter group."])
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 0, inserted: 4, reasons: [.localFilesNotAllowed])])
            == ["4 rows went in as INSERT statements: the connection doesn’t let imports send local files (“Let PuggleDB’s imports send local files” in its Advanced settings)."])
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 0, inserted: 4, reasons: [.localFilesRefused])])
            == ["4 rows went in as INSERT statements: LOAD DATA LOCAL INFILE was refused, though the server’s local_infile is ON and the connection sends local files."])
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 2, inserted: 0), Rows(loaded: 0, inserted: 3, reasons: [.engine("MEMORY"), .chosen])])
            == ["2 rows went in with LOAD DATA LOCAL INFILE, and 3 as INSERT statements: the table’s storage engine, MEMORY, has no transactions, so each row was a "
                + "statement of its own (a batch with a bad row couldn’t be undone). Also, the import was set to use them."])
        #expect(MySQLLoadNotes.sentences([]).isEmpty && MySQLLoadNotes.sentences([Rows(loaded: 0, inserted: 0)]).isEmpty)
        let notes = ["Data truncated for column 'price'", "Data truncated for column 'price'", "b", "c.", "d"].map { MySQLTransferTest.note($0) }
        #expect(MySQLLoadNotes.sentences([Rows(loaded: 3, inserted: 0, notes: notes)]).last
            == "The server noted: Data truncated for column 'price'. b. c. (and 1 more)")
    }

    @Test("A message’s row number, which counts rows of PuggleDB’s own statement, is taken out wherever its line ends: catches “at row 1” beside the file’s row 4,031")
    func rowNumbers() {
        #expect(MySQLLoadStatements.withoutRowNumber("Data too long for column 'name' at row 12") == "Data too long for column 'name'")
        #expect(MySQLLoadStatements.withoutRowNumber("Check constraint 'a at row 3 b' is violated.") == "Check constraint 'a at row 3 b' is violated.")
        #expect(MySQLLoadStatements.withoutRowNumber("Out of range value for column 'n' at row 1\nHint: x") == "Out of range value for column 'n'\nHint: x")
    }
}

extension RelationalTransferTest {
    /// A folder of its own for one test that doesn’t wait, removed afterwards.
    static func withFolderSync<T>(_ body: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-transfer-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try body(folder)
    }
}
