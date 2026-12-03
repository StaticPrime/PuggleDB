import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s bulk load: LOAD DATA LOCAL INFILE through the connection’s local file provider, INSERTs under
/// max_allowed_packet otherwise, all or nothing inside a savepoint, and every warning a failure.
@Suite("MySQL bulk load", .timeLimit(.minutes(1)))
struct MySQLBulkLoaderTests {
    static let columns = [MySQLTransferTest.column("id", "int", .integer), MySQLTransferTest.column("name", "varchar(40)", .text, position: 2)]
    static let rows: [RelationalRow] = [["1", "Ann"], ["2", "B\tob"], ["3", nil]]

    /// A connection that answers the facts query, counts INSERT rows, and answers LOAD DATA with `load` (the file’s rows
    /// to its events; by default every row kept).
    static func connection(localInfile: Bool = true, maxPacket: Int = 64 << 20, sqlMode: String = "STRICT_TRANS_TABLES",
                           load: @escaping @Sendable ([[String?]]) -> [RelationalEvent] = { MySQLTransferTest.loaded($0.count) }) -> ScriptedMySQLTransferConnection {
        ScriptedMySQLTransferConnection(database: "shop") { sql, loaded, _ in
            if sql.hasPrefix("SELECT @@GLOBAL.local_infile") { return MySQLTransferTest.facts(localInfile: localInfile, maxPacket: maxPacket, sqlMode: sqlMode) }
            if let loaded { return load(MySQLTransferTest.rows(ofLoadFile: loaded)) }
            if sql.hasPrefix("INSERT INTO") { return [Scripted.affected(sql.components(separatedBy: "), (").count)] }
            return [Scripted.affected(0)]
        }
    }

    static func loader(_ options: MySQLBulkLoader.Options = MySQLBulkLoader.Options()) -> MySQLBulkLoader {
        MySQLBulkLoader(anyDialect: MySQLTransferTestDialect(), options: options)
    }

    @Test("Rows go in through LOAD DATA LOCAL INFILE inside a savepoint of the open transaction, the provider answering only the statement’s file: catches rows sent another way, or a load that commits the caller’s transaction")
    func loadData() async throws {
        let connection = Self.connection()
        _ = try await connection.execute("START TRANSACTION")
        let result = try await Self.loader().run(MySQLTransferTest.stream(Self.rows, batchSize: 2), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        #expect(result == MySQLBulkLoader.Result(rows: 3, method: .loadData))
        let load = try #require(connection.sentLoads.first)
        #expect(load.statement.hasPrefix("LOAD DATA LOCAL INFILE '\(load.name)' INTO TABLE `shop`.`orders` CHARACTER SET utf8mb4"))
        #expect(MySQLTransferTest.rows(ofLoadFile: load.bytes) == Self.rows)
        #expect(connection.sentSQL.filter { !$0.hasPrefix("LOAD") }
            == ["START TRANSACTION", "SELECT @@GLOBAL.local_infile, @@max_allowed_packet, @@SESSION.sql_mode, @@innodb_rollback_on_timeout", "SAVEPOINT puggledb_load",
                "RELEASE SAVEPOINT puggledb_load"])
        #expect(await connection.transactionStatus == .inTransaction)
        #expect(await !connection.fetchesWarnings && !connection.hasLocalFileProvider)
    }

    @Test("Without an open transaction a load is a transaction of its own, committed at the end: catches a load half kept when it fails")
    func ownTransaction() async throws {
        let connection = Self.connection()
        _ = try await Self.loader().load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        #expect(connection.sentSQL.contains("START TRANSACTION") && connection.sentSQL.last == "COMMIT")
        #expect(await connection.transactionStatus == .idle)
    }

    @Test("A warning (which LOAD DATA LOCAL gives instead of an error) undoes the load and fails it with the server’s words, without PuggleDB’s row numbers; notes don’t: catches a duplicate dropped or a value changed without a word")
    func warningsFail() async throws {
        let connection = Self.connection { rows in
            MySQLTransferTest.loaded(rows.count - 1, warnings: [MySQLTransferTest.warning("Duplicate entry '2' for key 'orders.PRIMARY'", number: 1062),
                                                                MySQLTransferTest.warning("Data truncated for column 'name' at row 3")])
        }
        _ = try await connection.execute("START TRANSACTION")
        await #expect(throws: MySQLBulkLoadError(messages: [MySQLTransferTest.warning("Duplicate entry '2' for key 'orders.PRIMARY'", number: 1062),
                                                            MySQLTransferTest.warning("Data truncated for column 'name'")], rowsSent: 3)) {
            _ = try await Self.loader().run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        }
        #expect(connection.sentSQL.suffix(2) == ["ROLLBACK TO SAVEPOINT puggledb_load", "RELEASE SAVEPOINT puggledb_load"])
        let error = MySQLBulkLoadError(messages: [MySQLTransferTest.warning("Duplicate entry '2' for key 'orders.PRIMARY'", number: 1062), MySQLTransferTest.warning("x")])
        #expect(error.errorDescription == "Duplicate entry '2' for key 'orders.PRIMARY' (and 1 more problem)")
        #expect(error.serverMessage.isError && error.serverMessage.number == 1062 && RelationalTransferErrors.isServerRefusal(error))
        let noted = Self.connection { rows in MySQLTransferTest.loaded(rows.count, warnings: [MySQLTransferTest.note("Data truncated for column 'total' at row 1")]) }
        let result = try await Self.loader().run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: noted)
        #expect(result.rows == 3 && result.notes.map(\.message) == ["Data truncated for column 'total'"])
    }

    @Test("Rows the server leaves out without a warning fail the load too: catches a load that reports fewer rows as a success")
    func skippedRowsFail() async throws {
        let connection = Self.connection { _ in MySQLTransferTest.loaded(2) }
        await #expect(throws: MySQLBulkLoadError(messages: [], rowsSent: 3, rowsSkipped: 1)) {
            _ = try await Self.loader().run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        }
        #expect(connection.sentSQL.last == "ROLLBACK")
    }

    @Test("With local_infile off, rows go in as multi-row INSERTs of at most rowsPerInsert rows each: catches LOAD DATA sent to a server that refuses it")
    func insertsWhenLocalFilesAreOff() async throws {
        let connection = Self.connection(localInfile: false)
        let rows: [RelationalRow] = (1...5).map { [String($0), "n\($0)"] }
        let result = try await Self.loader(MySQLBulkLoader.Options(rowsPerInsert: 2)).run(MySQLTransferTest.stream(rows), into: MySQLTransferTest.orders,
                                                                                          columns: Self.columns, on: connection)
        #expect(result.rows == 5 && result.method == .inserts && connection.sentLoads.isEmpty)
        let inserts = connection.sentSQL.filter { $0.hasPrefix("INSERT") }
        #expect(inserts == ["INSERT INTO `shop`.`orders` (`id`, `name`) VALUES (1, 'n1'), (2, 'n2')", "INSERT INTO `shop`.`orders` (`id`, `name`) VALUES (3, 'n3'), (4, 'n4')",
                            "INSERT INTO `shop`.`orders` (`id`, `name`) VALUES (5, 'n5')"])
    }

    @Test("A load by INSERT statements stops at the first one that leaves a warning, undone, rather than running to its last row: catches a load of millions of rows that keeps every warning before it fails")
    func stopsAtTheFirstWarning() async throws {
        let connection = ScriptedMySQLTransferConnection(database: "shop") { sql, _, _ in
            if sql.hasPrefix("SELECT @@GLOBAL.local_infile") { return MySQLTransferTest.facts(localInfile: false, sqlMode: "") }
            guard sql.hasPrefix("INSERT INTO") else { return [Scripted.affected(0)] }
            return [Scripted.affected(2), .message(MySQLTransferTest.warning("Data truncated for column 'name' at row 2"))]
        }
        let rows: [RelationalRow] = (1...6).map { [String($0), "n\($0)"] }
        let error = await #expect(throws: MySQLBulkLoadError.self) {
            _ = try await Self.loader(MySQLBulkLoader.Options(rowsPerInsert: 2)).run(MySQLTransferTest.stream(rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        }
        #expect(error?.messages.map(\.message) == ["Data truncated for column 'name'"])
        #expect(connection.sentSQL.filter { $0.hasPrefix("INSERT INTO") }.count == 1 && connection.sentSQL.last == "ROLLBACK")
    }

    @Test("INSERT statements stay under max_allowed_packet, and a row too big for it fails with a sentence: catches a statement that makes the server drop the connection")
    func insertSizes() async throws {
        let connection = Self.connection(localInfile: false, maxPacket: 4096)
        let rows: [RelationalRow] = (1...8).map { [String($0), String(repeating: "x", count: 900)] }
        _ = try await Self.loader().run(MySQLTransferTest.stream(rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        let inserts = connection.sentSQL.filter { $0.hasPrefix("INSERT") }
        #expect(inserts.count > 1 && inserts.allSatisfy { $0.utf8.count <= 4096 - 1024 })
        #expect(inserts.reduce(0) { $0 + $1.components(separatedBy: "), (").count } == 8)
        let small = Self.connection(localInfile: false, maxPacket: 2048)
        let error = await #expect(throws: TransferError.self) {
            _ = try await Self.loader().run(MySQLTransferTest.stream([["1", String(repeating: "y", count: 1500)]]), into: MySQLTransferTest.orders,
                                            columns: Self.columns, on: small)
        }
        #expect(error?.message == "A row needs a statement of 1.5 KB, more than the server takes in one (max_allowed_packet is 2 KB). "
            + "An administrator can raise max_allowed_packet with SET PERSIST max_allowed_packet = 1073741824 (1 GB, the most it takes).")
        #expect(!small.sentSQL.contains { $0.hasPrefix("INSERT") })
    }

    @Test("A server or client that refuses local files before reading any row gets the rows as INSERTs instead; asking for LOAD DATA alone says why: catches an import that fails where INSERTs would work")
    func refusedLocalFiles() async throws {
        let connection = Self.connection()
        connection.refusesLocalFiles = true
        let result = try await Self.loader().run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        #expect(result.method == .inserts && result.rows == 3 && result.reason == .localFilesNotAllowed)
        let chosen = try await Self.loader(MySQLBulkLoader.Options(method: .inserts)).run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders,
                                                                                          columns: Self.columns, on: Self.connection())
        #expect(chosen.reason == .chosen)
        let refused = Self.connection()
        refused.refusesLocalFiles = true
        await #expect(throws: TransferError(MySQLLoadFacts.localFilesRefusedSentence)) {
            _ = try await Self.loader(MySQLBulkLoader.Options(method: .loadData)).run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders,
                                                                                    columns: Self.columns, on: refused)
        }
        await #expect(throws: TransferError(MySQLLoadFacts.localFilesOffSentence(server: nil))) {
            _ = try await Self.loader(MySQLBulkLoader.Options(method: .loadData)).run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders,
                                                                                    columns: Self.columns, on: Self.connection(localInfile: false))
        }
    }

    @Test("The provider refuses a file the server asks for by another name, so nothing is sent from it: catches a server reading a file PuggleDB didn’t choose")
    func otherFileRefused() async throws {
        let connection = Self.connection()
        connection.requestedName = "/etc/passwd"
        let result = try await Self.loader().run(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: connection)
        #expect(connection.sentLoads.isEmpty && result.method == .inserts)
    }

    @Test("Writing AUTO_INCREMENT values sets NO_AUTO_VALUE_ON_ZERO for the load and puts sql_mode back, unless it’s set already: catches an id of 0 renumbered")
    func zeroIdentity() async throws {
        let columns = [MySQLTransferTest.column("id", "int", .integer, identity: true), MySQLTransferTest.column("name", "varchar(40)", .text, position: 2)]
        let connection = Self.connection()
        _ = try await Self.loader().run(MySQLTransferTest.stream([["0", "zero"]]), into: MySQLTransferTest.orders, columns: columns, on: connection)
        let identity = MySQLTransferSQL.keepingZeroIdentity(variable: "puggledb_load_sql_mode")
        #expect(connection.sentSQL.contains(identity.enable[0]) && connection.sentSQL.last == identity.disable[0])
        let already = Self.connection(sqlMode: "STRICT_TRANS_TABLES,NO_AUTO_VALUE_ON_ZERO")
        _ = try await Self.loader().run(MySQLTransferTest.stream([["0", "zero"]]), into: MySQLTransferTest.orders, columns: columns, on: already)
        #expect(!already.sentSQL.contains(identity.enable[0]))
    }

    @Test("A load refuses a connection that isn’t MySQL’s, and columns it can’t write, before sending anything: catches a crash or a statement the server refuses part way")
    func refusesBeforeSending() async throws {
        let other = ScriptedRelationalConnection(database: "shop") { _, _, _ in [] }
        await #expect(throws: TransferError("A MySQL bulk load needs an Amazon Aurora MySQL or MySQL connection.")) {
            _ = try await Self.loader().load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: other)
        }
        let connection = Self.connection()
        await #expect(throws: TransferError.self) {
            _ = try await Self.loader().load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders,
                                             columns: [MySQLTransferTest.column("p", "point", .spatial)], on: connection)
        }
        // INSERT statements write spatial values, but no statement writes a generated column’s.
        await #expect(throws: TransferError.self) {
            _ = try await Self.loader(MySQLBulkLoader.Options(method: .inserts)).load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders,
                                                                                     columns: [MySQLTransferTest.column("d", "int", .integer, computed: "id * 2")], on: connection)
        }
        #expect(connection.sentSQL.isEmpty)
    }

    @Test("An import through MySQL’s bulk load keeps the good rows and reports the one the server refuses, with its row: catches a whole file lost to one duplicate")
    func importFindsTheBadRow() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = MySQLTransferTestDialect()
            let customers = RelationalObjectRef(database: "shop", schema: "", name: "customers")
            dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: customers, kind: .table),
                                                      columns: [RelationalTransferTest.column("id", RelationalColumnType(name: "int", category: .integer), position: 1),
                                                                RelationalTransferTest.column("name", RelationalColumnType(name: "varchar(40)", category: .text), position: 2)]))
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, _ in
                if sql.hasPrefix("SELECT @@GLOBAL.local_infile") { return MySQLTransferTest.facts() }
                if let loaded {
                    let rows = MySQLTransferTest.rows(ofLoadFile: loaded)
                    let bad = rows.filter { $0.first == "2" }.count
                    return MySQLTransferTest.loaded(rows.count - bad, warnings: bad > 0 ? [MySQLTransferTest.warning("Duplicate entry '2' for key 'customers.PRIMARY'", number: 1062)] : [])
                }
                return [Scripted.affected(0)]
            }
            let file = try RelationalTransferTest.file("customers.csv", "id,name\n1,Ann\n2,Bob\n3,Cy\n4,Di\n", in: folder)
            let report = try await RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: customers, method: .bulkLoad)
                .run(session: session)
            #expect(report.documents == 3 && report.failed == 1)
            #expect(report.issues == [TransferIssue(location: "row 3", message: "Duplicate entry '2' for key 'customers.PRIMARY'")])
            let kept = session.connections.flatMap(\.connection.sentLoads).map { MySQLTransferTest.rows(ofLoadFile: $0.bytes) }
            #expect(kept.contains([["1", "Ann"]]) || kept.contains([["1", "Ann"], ["2", "Bob"]]))
        }
    }

    @Test("A recorder set around an import hears how each load went in, LOAD DATA or INSERTs, with the server’s notes; failed loads aren’t heard: catches an Import report that can’t say which load method ran")
    func recorderHearsTheMethod() async throws {
        let loading = Self.connection { rows in MySQLTransferTest.loaded(rows.count, warnings: [MySQLTransferTest.note("Data truncated for column 'name' at row 1")]) }
        let recorder = MySQLBulkLoader.Recorder()
        try await MySQLBulkLoader.$recorder.withValue(recorder) {
            _ = try await Self.loader().load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: loading)
            _ = try await Self.loader().load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns,
                                             on: Self.connection(localInfile: false))
            let refusing = Self.connection { rows in
                MySQLTransferTest.loaded(rows.count - 1, warnings: [MySQLTransferTest.warning("Duplicate entry '1' for key 'orders.PRIMARY'", number: 1062)])
            }
            _ = try? await Self.loader().load(MySQLTransferTest.stream(Self.rows), into: MySQLTransferTest.orders, columns: Self.columns, on: refusing)
        }
        #expect(recorder.results.map(\.method) == [.loadData, .inserts])
        #expect(recorder.results.map(\.rows) == [3, 3])
        #expect(recorder.results.map(\.reason) == [nil, .localFilesOff])
        #expect(recorder.results.first?.notes.map(\.number) == [1265])
        #expect(MySQLBulkLoader.recorder == nil)
    }
}

