import Foundation
import Testing
@testable import PuggleDBKit

/// The SQL Server client against real servers: results and messages in the server’s order, parameters, procedures,
/// cancelling and time limits, transactions, row and value limits, SET options and resets, pools and read-only
/// connections.
@Suite("Live: SQL Server client", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct LiveSQLServerClientTests {
    // MARK: Signing in

    @Test("A session signs in with mandatory encryption, says what the server is, and runs a query: catches a broken TLS handshake inside PRELOGIN")
    func signsIn() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let server = session.server
        let result = try await session.query("SELECT 1 AS one, N'pug' AS name", in: session.defaultDatabase)
        await session.disconnect()
        // The server the run points at, SQL Server 2022 (16) or 2025 (17): either signs in over TDS 7.4.
        #expect([16, 17].contains(server.majorVersion) && server.productVersion.hasPrefix("\(server.majorVersion).") && server.isEncrypted
                    && server.tdsVersion == "7.4", "\(server.productVersion), TDS \(server.tdsVersion), encrypted: \(server.isEncrypted)")
        #expect(server.engineEdition == .enterprise && server.hostPlatform == "Linux" && server.login == SQLServerLive.user)
        #expect(server.defaultDatabase == "master" && !server.collation.isEmpty && !server.edition.isEmpty)
        #expect(result.rows == [["1", "pug"]])
        #expect(result.columns.map(\.name) == ["one", "name"] && result.columns.map(\.type.category) == [.integer, .text])
    }

    @Test("SQL Server 2025 takes the json and vector features, and their values read as text: catches a 2025 type left undecoded")
    func sqlServer2025() async throws {
        guard SQLServerLive.is2025Available else { return }
        try await SQLServerLive.withScratchDatabase("client2025", on: .sql2025) { session, database in
            #expect(session.server.majorVersion == 17)
            let result = try await session.query("""
                SELECT CAST(N'{"a":1}' AS json) AS doc, CAST('[1,2.5,-3]' AS vector(3)) AS embedding
                """, in: database)
            #expect(result.columns.map(\.type.category) == [.json, .vector])
            #expect(result.rows.first?[0] == #"{"a":1}"#)
            #expect(result.rows.first?[1] == "[1,2.5,-3]")
        }
    }

    // MARK: Results and messages

    @Test("A batch streams its messages, result sets, counts and errors in the server’s order, and goes on after a statement’s error: catches an error that ends the stream")
    func batchOrder() async throws {
        try await SQLServerLive.withScratchDatabase("clientorder", on: .sql2022) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.pets (id int PRIMARY KEY, name nvarchar(20), price decimal(10,2))", in: database)
            let connection = try await session.openConnection(database: database)
            let events = try await ClientEvents.all(connection.run("""
                PRINT 'starting';
                INSERT INTO dbo.pets VALUES (1, N'Pug', 12.50), (2, N'Beagle', NULL);
                SELECT id, name, price FROM dbo.pets ORDER BY id;
                RAISERROR('pugs only', 16, 1);
                SELECT COUNT(*) AS n FROM dbo.pets;
                """))
            #expect(ClientEvents.kinds(events) == ["message", "affected", "columns", "rows", "end", "message", "columns", "rows", "end"])
            #expect(ClientEvents.rows(events) == [["1", "Pug", "12.50"], ["2", "Beagle", nil], ["2"]])
            let messages = events.compactMap { if case .message(let message) = $0 { message } else { nil } }
            #expect(messages.first?.message == "starting" && messages.first?.severity == .info)
            #expect(messages.last?.number == 50000 && messages.last?.severity == .error && messages.last?.line == 4 && messages.last?.level == 16)
            #expect(events.contains(.rowsAffected(2, summary: "(2 rows affected)")))
            #expect(events.contains(.resultEnded(rowCount: 2, summary: "(2 rows affected)")))
            // Result columns name their types with lengths and precision, as bulk loads and editors declare them.
            if case .columns(let columns)? = events.first(where: { if case .columns = $0 { true } else { false } }) {
                #expect(columns.map(\.type.name) == ["int", "nvarchar(20)", "decimal(10,2)"])
                #expect(columns.map(\.type.category) == [.integer, .text, .decimal])
            }
            // An error that ends the batch (a missing table) ends the stream normally, with its message.
            let aborted = try await ClientEvents.all(connection.run("SELECT 1; SELECT * FROM dbo.missing_table; SELECT 2;"))
            #expect(ClientEvents.kinds(aborted) == ["columns", "rows", "end", "message"])
            #expect(ClientEvents.messages(aborted).last == "Invalid object name 'dbo.missing_table'.")
            await connection.close()
        }
    }

    @Test("A gathered run throws the first error once it has ended, and SET NOCOUNT ON leaves out the counts: catches counts the server didn't send")
    func gatheredErrors() async throws {
        try await SQLServerLive.withScratchDatabase("clientgather", on: .sql2022) { session, database in
            await #expect(throws: RelationalStatementError.self) {
                _ = try await session.execute("SELECT 1; RAISERROR('pugs only', 16, 1); SELECT 2;", in: database)
            }
            let connection = try await session.openConnection(database: database)
            let events = try await ClientEvents.all(connection.run("SET NOCOUNT ON; CREATE TABLE #t (a int); INSERT INTO #t VALUES (1); SELECT a FROM #t;"))
            await connection.close()
            #expect(ClientEvents.kinds(events) == ["columns", "rows", "end"])
            #expect(events.contains(.resultEnded(rowCount: 1, summary: "")))
        }
    }

    @Test("USE changes the connection’s database and says so, and a pooled connection left elsewhere is reset before it’s lent again: catches a pool handing out the wrong database")
    func useAndPools() async throws {
        try await SQLServerLive.withScratchDatabase("clientuse", on: .sql2022) { session, database in
            let connection = try await session.openConnection(database: database)
            let events = try await ClientEvents.all(connection.run("USE master; SELECT DB_NAME();"))
            #expect(events.contains(.databaseChanged("master")))
            #expect(await connection.currentDatabase == "master")
            await connection.close()
            _ = try await session.execute("USE master;", in: database)
            let name = try await session.query("SELECT DB_NAME()", in: database).rows.first?.first ?? nil
            #expect(name == database)
        }
    }

    @Test("The message handler hears PRINT output as the run goes: catches messages kept only in the stream")
    func messageHandler() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let connection = try await session.openConnection(database: nil)
        let heard = LockedValue<[String]>([])
        await connection.setMessageHandler { message in heard.withLock { $0.append(message.message) } }
        _ = try await connection.execute("PRINT 'one'; PRINT N'två'")
        await connection.close()
        await session.disconnect()
        #expect(heard.value == ["one", "två"])
    }

    // MARK: Parameters and procedures

    @Test("Parameters go through sp_executesql as their types, NULL included, and unnamed ones as @P1…: catches parameters sent as the wrong type")
    func parameters() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let result = try await session.query(
            "SELECT @id + 1, @name, @price * 2, SQL_VARIANT_PROPERTY(@price, 'BaseType'), @data, @nothing, @P6",
            parameters: [
                RelationalParameter(name: "@id", value: "41", type: RelationalColumnType(name: "int", category: .integer)),
                RelationalParameter(name: "name", value: "Påskägg", type: nil),
                RelationalParameter(name: "@price", value: "12.25", type: RelationalColumnType(name: "decimal(10,2)", category: .decimal)),
                RelationalParameter(name: "@data", value: "0x0102FF", type: RelationalColumnType(name: "varbinary(10)", category: .binary)),
                RelationalParameter(name: "@nothing", value: nil, type: RelationalColumnType(name: "int", category: .integer)),
                RelationalParameter(name: nil, value: "6", type: RelationalColumnType(name: "bigint", category: .integer)),
            ], in: "master"
        )
        await session.disconnect()
        #expect(result.rows == [["42", "Påskägg", "24.50", "decimal", "0x0102FF", nil, "6"]])
    }

    @Test("A procedure call streams its rows, then its output parameters and return status: catches output parameters lost or out of order")
    func procedureCall() async throws {
        try await SQLServerLive.withScratchDatabase("clientproc", on: .sql2022) { session, database in
            _ = try await session.execute("""
                CREATE PROCEDURE dbo.double_it @value int, @doubled int OUTPUT, @note nvarchar(50) OUTPUT AS
                BEGIN
                    SELECT @value AS value;
                    SET @doubled = @value * 2;
                    SET @note = N'done';
                    RETURN 7;
                END
                """, in: database)
            let connection = try await session.openConnection(database: database)
            let events = try await ClientEvents.all(connection.callProcedure("dbo.double_it", parameters: [
                SQLServerParameter(name: "@value", typeName: "int", value: "21"),
                SQLServerParameter(name: "@doubled", typeName: "int", value: nil, isOutput: true),
                SQLServerParameter(name: "@note", typeName: "nvarchar(50)", value: nil, isOutput: true),
            ], options: RelationalExecuteOptions()))
            await connection.close()
            #expect(ClientEvents.kinds(events) == ["columns", "rows", "end", "output", "status"])
            #expect(events.contains(.outputParameters(["@doubled": "42", "@note": "done"])))
            #expect(events.contains(.returnStatus(7)))
        }
    }

    // MARK: Cancelling and limits

    @Test("Cancelling a running statement stops it on the server, the stream throws CancellationError, and the connection goes on: catches a connection left waiting for the attention’s answer")
    func cancel() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let connection = try await session.openConnection(database: nil)
        // The statement says when it's running, so the task is cancelled while it waits for the server.
        let running = LockedValue(false)
        await connection.setMessageHandler { message in
            if message.message == "running" { running.set(true) }
        }
        let started = ContinuousClock.now
        let task = Task { try await ClientEvents.all(connection.run("RAISERROR('running', 0, 1) WITH NOWAIT; WAITFOR DELAY '00:00:30'; SELECT 1")) }
        while !running.value { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(15))
        let after = try await connection.query("SELECT 2")
        #expect(after.rows == [["2"]])
        // cancel() stops whatever runs, from another task.
        running.set(false)
        let second = Task { try await ClientEvents.all(connection.run("RAISERROR('running', 0, 1) WITH NOWAIT; WAITFOR DELAY '00:00:30'")) }
        while !running.value { try await Task.sleep(for: .milliseconds(20)) }
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await second.value }
        #expect(try await connection.query("SELECT 3").rows == [["3"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("A run past its time limit is cancelled on the server and throws a timeout, and the connection goes on: catches a time limit that leaves the statement running")
    func timeout() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let connection = try await session.openConnection(database: nil)
        do {
            _ = try await connection.execute("WAITFOR DELAY '00:00:20'", parameters: [], options: RelationalExecuteOptions(timeout: .seconds(1)))
            Issue.record("The statement didn't time out.")
        } catch let error as any RelationalServerError {
            #expect(error.isTimeout)
        }
        #expect(try await connection.query("SELECT 4").rows == [["4"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("Ending the iteration early stops the rest of a large result, and the connection goes on: catches a dropped stream that leaves the turn held")
    func earlyStop() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let connection = try await session.openConnection(database: nil)
        var seen = 0
        for try await event in connection.run("SELECT a.object_id FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b") {
            if case .rows(let batch) = event {
                seen += batch.rows.count
                break
            }
        }
        #expect(seen > 0)
        #expect(try await connection.query("SELECT 5").rows == [["5"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("maxRows keeps the first rows of each result set and counts them all; maxValueLength cuts big values and marks them: catches a limit that stops reading the stream")
    func limits() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let connection = try await session.openConnection(database: nil)
        let events = try await ClientEvents.all(connection.run(
            "SELECT TOP (50) object_id FROM sys.all_objects; SELECT REPLICATE(CAST(N'x' AS nvarchar(max)), 5000000) AS big, 0x0102030405 AS bytes; SELECT 6",
            parameters: [], options: RelationalExecuteOptions(maxRows: 3, maxValueLength: 100)
        ))
        let flattened = ClientEvents.flattened(events)
        guard case .rows(let first) = flattened[1], case .rows(let second) = flattened[4], case .rows(let third) = flattened[7] else {
            Issue.record("Unexpected events: \(ClientEvents.kinds(events))")
            return
        }
        #expect(first.rows.count == 3)
        #expect(flattened[2] == .resultEnded(rowCount: 50, summary: "(50 rows affected)"))
        #expect(second.rows.first?[0]?.count == 100 && second.rows.first?[1] == "0x0102030405")
        #expect(second.truncatedCells == [RelationalCellIndex(row: 0, column: 0)])
        #expect(third.rows == [["6"]])
        let whole = try await connection.query("SELECT DATALENGTH(REPLICATE(CAST(N'y' AS nvarchar(max)), 3000000)), REPLICATE(CAST(N'z' AS nvarchar(max)), 3000000)")
        #expect(whole.rows.first?[0] == "6000000" && whole.rows.first?[1]?.count == 3_000_000)
        await connection.close()
        await session.disconnect()
    }

    // MARK: Transactions and session state

    @Test("Transactions are tracked from the server’s changes and their descriptor goes with later batches: catches a statement in a transaction sent without it")
    func transactions() async throws {
        try await SQLServerLive.withScratchDatabase("clienttx", on: .sql2022) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.t (a int)", in: database)
            let connection = try await session.openConnection(database: database)
            let begin = try await ClientEvents.all(connection.run("BEGIN TRANSACTION"))
            #expect(begin.contains(.transactionStatus(.inTransaction)))
            #expect(await connection.transactionStatus == .inTransaction)
            _ = try await connection.execute("INSERT INTO dbo.t VALUES (1)")
            #expect(try await connection.query("SELECT @@TRANCOUNT").rows == [["1"]])
            let rollback = try await ClientEvents.all(connection.run("ROLLBACK"))
            #expect(rollback.contains(.transactionStatus(.idle)))
            #expect(await connection.transactionStatus == .idle)
            #expect(try await connection.query("SELECT COUNT(*) FROM dbo.t").rows == [["0"]])
            _ = try await connection.execute("BEGIN TRAN; INSERT INTO dbo.t VALUES (2); COMMIT")
            #expect(try await connection.query("SELECT COUNT(*) FROM dbo.t").rows == [["1"]])
            await connection.close()
        }
    }

    @Test("SET options stay with the connection until a reset, which also drops temporary tables and an open transaction: catches a reset that keeps the session’s state")
    func applyAndReset() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        let connection = try await session.openConnection(database: nil)
        var options = SQLServerSessionOptions()
        options.noCount = true
        options.isolationLevel = .serializable
        try await connection.apply(options)
        #expect(try await connection.query("SELECT CAST(@@OPTIONS & 512 AS int)").rows == [["512"]])
        _ = try await connection.execute("CREATE TABLE #scratch (a int); BEGIN TRANSACTION")
        #expect(await connection.transactionStatus == .inTransaction)
        try await connection.reset()
        #expect(await connection.transactionStatus == .idle)
        #expect(try await connection.query("SELECT CAST(@@OPTIONS & 512 AS int), OBJECT_ID('tempdb..#scratch'), @@TRANCOUNT").rows == [["0", nil, "0"]])
        let defaults = try await connection.query("SELECT SESSIONPROPERTY('ARITHABORT'), SESSIONPROPERTY('QUOTED_IDENTIFIER'), SESSIONPROPERTY('ANSI_NULLS')")
        #expect(defaults.rows == [["1", "1", "1"]])
        await connection.close()
        await session.disconnect()
    }

    // MARK: The session

    @Test("The session lists databases with their facts, and counts what each connection sends and receives: catches a database list that fails for the scratch database")
    func databasesAndStatistics() async throws {
        try await SQLServerLive.withScratchDatabase("clientdbs", on: .sql2022) { session, database in
            let databases = try await session.databases()
            let master = databases.first { $0.name == "master" }
            let scratch = databases.first { $0.name == database }
            #expect(master?.isSystem == true && master?.state == "ONLINE")
            #expect(scratch?.isSystem == false && scratch?.allowsConnections == true && (scratch?.sizeBytes ?? 0) > 0)
            let connection = try await session.openConnection(database: database)
            let before = await connection.clientStatistics
            _ = try await connection.execute("SELECT name FROM sys.all_objects")
            let after = await connection.clientStatistics
            let delta = after.since(before)
            #expect(delta.roundTrips == 1 && delta.packetsSent == 1 && delta.packetsReceived >= 1 && delta.bytesReceived > 1_000)
            #expect(delta.selectStatements == 1 && delta.rowsSelected > 100 && delta.totalTime >= delta.serverTime)
            await connection.close()
        }
    }

    @Test("A read-only connection refuses writes before sending them, runs reads, and refuses bulk loads and procedures that aren’t SQL Server’s readers: catches a write that reaches the server")
    func readOnly() async throws {
        try await SQLServerLive.withScratchDatabase("clientro", on: .sql2022) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.t (a int); INSERT INTO dbo.t VALUES (1)", in: database)
            var profile = SQLServerLive.profile(for: .sql2022, database: database)
            profile.isReadOnly = true
            let readOnly = try await SQLServerLive.connector(readOnlyRefusal: SQLServerLive.simpleRefusal).connect(profile, secrets: SQLServerLive.secrets)
            let connection = try await readOnly.openConnection(database: database)
            await #expect(throws: DatabaseError.self) { _ = try await connection.execute("UPDATE dbo.t SET a = 2") }
            #expect(try await connection.query("SELECT a FROM dbo.t").rows == [["1"]])
            await #expect(throws: DatabaseError.self) {
                _ = try await ClientEvents.all(connection.callProcedure("dbo.anything", parameters: [], options: RelationalExecuteOptions()))
            }
            let who = try await ClientEvents.all(connection.callProcedure("sys.sp_who", parameters: [], options: RelationalExecuteOptions()))
            #expect(!ClientEvents.rows(who).isEmpty)
            await #expect(throws: DatabaseError.self) {
                _ = try await connection.bulkLoad(into: RelationalObjectRef(database: database, schema: "dbo", name: "t"), columns: [SQLServerBulkColumn(name: "a", typeName: "int")],
                                                  rows: AsyncThrowingStream { $0.finish() }, options: SQLServerBulkLoadOptions())
            }
            await connection.close()
            await readOnly.disconnect()
            // The syntax layer's own check, as the app connects.
            let real = try await SQLServerLive.connector().connect(profile, secrets: SQLServerLive.secrets)
            await #expect(throws: DatabaseError.self) { _ = try await real.execute("DELETE FROM dbo.t", in: database) }
            #expect(try await real.query("SELECT COUNT(*) FROM dbo.t", in: database).rows == [["1"]])
            await real.disconnect()
        }
    }

    @Test("Test Connection reports each step with what it found, and a wrong password fails the sign-in step with a sentence: catches a step left running")
    func testConnection() async throws {
        // The product the server is by the version it reports, SQL Server 2022 or 2025, which the steps name.
        let session = try await SQLServerLive.session(for: .sql2022)
        let product = SQLServerServerInfo.productName(session.server.majorVersion)
        await session.disconnect()
        #expect(["SQL Server 2022", "SQL Server 2025"].contains(product), "\(product)")
        let log = ClientStepLog()
        let result = try await SQLServerLive.connector().test(SQLServerLive.profile(for: .sql2022), secrets: SQLServerLive.secrets) { log.record($0) }
        #expect(result.serverDescription.hasPrefix(product + " (") && result.tlsVersion == "TLS 1.2" && result.databases.contains("master"),
                "\(result.serverDescription), \(String(describing: result.tlsVersion))")
        #expect(log.outcome(.tunneling)?.outcome == .skipped && log.outcome(.connecting)?.outcome == .succeeded && log.outcome(.authenticating)?.outcome == .succeeded)
        #expect(log.outcome(.serverVersion)?.detail.hasPrefix(product + " (") == true && log.outcome(.listingDatabases)?.outcome == .succeeded,
                "\(log.outcome(.serverVersion)?.detail ?? "no version step")")
        let failed = ClientStepLog()
        await #expect(throws: DatabaseError.self) {
            _ = try await SQLServerLive.connector().test(SQLServerLive.profile(for: .sql2022), secrets: ConnectionSecrets(password: "wrong-password")) { failed.record($0) }
        }
        #expect(failed.outcome(.authenticating)?.outcome == .failed)
        #expect(failed.outcome(.authenticating)?.detail.contains("user name or password is wrong") == true)
    }
}
