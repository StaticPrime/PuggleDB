import Foundation
import Testing
@testable import PuggleDBKit

/// The SQL Server client against the scripted server: signing in, events in the server’s order, parameters and
/// procedures, transactions, cancelling and time limits, limits, read-only refusals, pools and their resets, Test
/// Connection, bulk loads, strict encryption and client statistics.
@Suite("SQL Server client", .timeLimit(.minutes(1)))
struct SQLServerClientScriptedTests {
    private func connect(_ server: ScriptedTDSServer, database: String = "", connector: SQLServerConnector = .scripted(),
                         _ configure: (inout SQLServerProfile) -> Void = { _ in }) async throws -> any SQLServerSession {
        try await connector.connect(server.profile(database: database, configure), secrets: server.secrets)
    }

    /// Waits until the server has received `count` script requests.
    private func waitForRequests(_ server: ScriptedTDSServer, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while server.requests.count < count {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A session signs in with the profile’s login and features, sets SQL Server’s interactive options, reads the server’s facts and runs a query: catches a login the server can’t read")
    func signsIn() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in [.rows([.init("name", "nvarchar(20)"), .init("age", "int")], [["Otis", "3"], ["Nala", nil]])] }
        }
        defer { server.stop() }
        let session = try await connect(server, database: "shop")
        let result = try await session.query("SELECT name, age FROM dbo.pets", in: "shop")
        await session.disconnect()
        #expect(result.rows == [["Otis", "3"], ["Nala", nil]])
        #expect(result.columns.map(\.type.name) == ["nvarchar(20)", "int"])
        let login = try #require(server.logins.first)
        #expect(login.user == "sa" && login.password == "Pug-Pass-1" && login.database == "shop" && login.applicationName == "PuggleDB")
        #expect(login.tdsVersion == TDSLogin.tds74 && login.features.contains(0x0A) && !login.readOnlyIntent && login.serverName == "127.0.0.1")
        #expect(session.server.productVersion == "16.0.4135.4" && session.server.majorVersion == 16 && session.server.engineEdition == .enterprise)
        #expect(session.defaultDatabase == "shop" && !session.server.isEncrypted && session.server.tdsVersion == "7.4")
        #expect(server.batches.first?.hasPrefix("SET ROWCOUNT 0 SET TEXTSIZE 2147483647 SET NOCOUNT OFF") == true)
        #expect(server.batches.first?.contains("SET ARITHABORT ON") == true)
        #expect(server.events.contains(.prelogin(encryption: TDSPrelogin.Encryption.off.rawValue)))
    }

    @Test("A run streams messages, result sets, counts and errors in the server’s order, and goes on after an error: catches events reordered or a stream that ends at the first error")
    func serverOrder() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in
                [.message("starting"), .rows([.init("a", "int")], [["1"], ["2"]]), .count(3), .error("pugs only", number: 50000, line: 4),
                 .rows([.init("b", "decimal(10,2)")], [["12.50"]])]
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let events = try await ClientEvents.all(connection.run("SELECT 1"))
        #expect(ClientEvents.kinds(events) == ["message", "columns", "rows", "end", "affected", "message", "columns", "rows", "end"])
        #expect(ClientEvents.rows(events) == [["1"], ["2"], ["12.50"]])
        #expect(events.contains(.resultEnded(rowCount: 2, summary: "(2 rows affected)")) && events.contains(.rowsAffected(3, summary: "(3 rows affected)")))
        let error = events.compactMap { if case .message(let message) = $0, message.isError { message } else { nil } }.first
        #expect(error?.number == 50000 && error?.line == 4 && error?.level == 16 && error?.server == "SCRIPTED")
        await #expect(throws: RelationalStatementError.self) { _ = try await connection.execute("SELECT 1") }
        await connection.close()
        await session.disconnect()
    }

    @Test("Parameters go through sp_executesql with their names and types, unnamed ones as @P1…, and a procedure call returns its output parameters, then its status: catches a parameter sent without its type")
    func parametersAndProcedures() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in
                switch request.kind {
                case .executeSQL: [.rows([.init("v", "int")], [["1"]])]
                case .procedure: [.rows([.init("v", "int")], [["7"]]), .outputParameter(name: "@total", value: "42", typeName: "int"), .returnStatus(5)]
                case .batch: []
                }
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        _ = try await session.execute("SELECT @id, @P2", parameters: [
            RelationalParameter(name: "@id", value: "41", type: RelationalColumnType(name: "int", category: .integer)),
            RelationalParameter(name: nil, value: "Påsk", type: nil),
        ], in: session.defaultDatabase)
        let call = try #require(server.requests.first)
        #expect(call.kind == .executeSQL && call.sql == "SELECT @id, @P2")
        #expect(call.parameters == [
            ScriptedTDSServer.Parameter(name: "@id", value: "41", typeName: "int", isOutput: false),
            ScriptedTDSServer.Parameter(name: "@P2", value: "Påsk", typeName: "nvarchar(4000)", isOutput: false),
        ])
        let connection = try await session.openConnection(database: nil)
        let events = try await ClientEvents.all(connection.callProcedure("dbo.totals", parameters: [
            SQLServerParameter(name: "@shop", typeName: "nvarchar(20)", value: "north"),
            SQLServerParameter(name: "total", typeName: "int", value: nil, isOutput: true),
        ], options: RelationalExecuteOptions()))
        #expect(ClientEvents.kinds(events) == ["columns", "rows", "end", "output", "status"])
        #expect(events.contains(.outputParameters(["@total": "42"])) && events.contains(.returnStatus(5)))
        let procedure = try #require(server.requests.last)
        #expect(procedure.kind == .procedure && procedure.procedure == "dbo.totals")
        #expect(procedure.parameters.map(\.name) == ["@shop", "@total"] && procedure.parameters.map(\.isOutput) == [false, true])
        await connection.close()
        await session.disconnect()
    }

    @Test("A transaction’s descriptor from the server goes with every later request until it ends: catches a statement in a transaction sent outside it")
    func transactions() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in
                switch request.sql {
                case "BEGIN TRANSACTION": [.beginTransaction]
                case "COMMIT": [.commitTransaction]
                default: [.count(1)]
                }
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let begin = try await ClientEvents.all(connection.run("BEGIN TRANSACTION"))
        let afterBegin = await connection.transactionStatus
        #expect(begin.contains(.transactionStatus(.inTransaction)) && afterBegin == .inTransaction)
        _ = try await connection.execute("UPDATE t SET a = 1")
        let commit = try await ClientEvents.all(connection.run("COMMIT"))
        let afterCommit = await connection.transactionStatus
        #expect(commit.contains(.transactionStatus(.idle)) && afterCommit == .idle)
        _ = try await connection.execute("UPDATE t SET a = 2")
        let descriptors = server.requests.map(\.transaction)
        #expect(descriptors[0] == 0 && descriptors[1] != 0 && descriptors[2] == descriptors[1] && descriptors[3] == 0)
        await connection.close()
        await session.disconnect()
    }

    @Test("Cancelling stops the server’s work with an attention, the stream throws CancellationError and the connection goes on; a time limit throws a timeout: catches a connection left out of step after a cancel")
    func cancelAndTimeout() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in request.sql.hasPrefix("WAITFOR") ? [.delay(.seconds(30)), .rows([.init("a", "int")], [["1"]])] : [.rows([.init("a", "int")], [["2"]])] }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let task = Task { try await ClientEvents.all(connection.run("WAITFOR DELAY '00:00:30'")) }
        try await waitForRequests(server, count: 1)
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(server.events.contains(.attention))
        #expect(try await connection.query("SELECT 2").rows == [["2"]])
        do {
            _ = try await connection.execute("WAITFOR DELAY '00:00:30'", parameters: [], options: RelationalExecuteOptions(timeout: .milliseconds(300)))
            Issue.record("The run didn't time out.")
        } catch let error as any RelationalServerError {
            #expect(error.isTimeout)
        }
        #expect(try await connection.query("SELECT 2").rows == [["2"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("maxRows keeps the first rows and counts them all, and maxValueLength cuts long values and marks them: catches rows past the limit kept in memory")
    func limits() async throws {
        let long = String(repeating: "x", count: 5_000)
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in [.rows([.init("id", "int"), .init("note", "nvarchar(max)")], (1...10).map { [String($0), long] })] }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let events = ClientEvents.flattened(try await ClientEvents.all(connection.run("SELECT 1", parameters: [],
                                                                                        options: RelationalExecuteOptions(maxRows: 3, maxValueLength: 10))))
        guard case .rows(let batch) = events[1] else {
            Issue.record("No rows: \(events)")
            return
        }
        #expect(batch.rows.count == 3 && batch.rows[0][1] == "xxxxxxxxxx" && batch.truncatedCells.count == 3)
        #expect(events[2] == .resultEnded(rowCount: 10, summary: "(10 rows affected)"))
        let gathered = try await connection.execute("SELECT 1", parameters: [], options: RelationalExecuteOptions(maxRows: 3))
        #expect(gathered.first?.isCut == true && gathered.first?.rowsAffected == 10)
        await connection.close()
        await session.disconnect()
    }

    @Test("A read-only connection refuses writes before they’re sent, procedures that aren’t SQL Server’s readers, and bulk loads: catches a write that reaches the server")
    func readOnly() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in [.rows([.init("a", "int")], [["1"]])] }
        }
        defer { server.stop() }
        let session = try await connect(server) { $0.isReadOnly = true }
        await #expect(throws: DatabaseError.self) { _ = try await session.execute("UPDATE t SET a = 1", in: session.defaultDatabase) }
        #expect(try await session.query("SELECT a FROM t", in: session.defaultDatabase).rows == [["1"]])
        let connection = try await session.openConnection(database: nil)
        await #expect(throws: DatabaseError.self) {
            _ = try await ClientEvents.all(connection.callProcedure("dbo.change_things", parameters: [], options: RelationalExecuteOptions()))
        }
        _ = try await ClientEvents.all(connection.callProcedure("sys.sp_who", parameters: [], options: RelationalExecuteOptions()))
        await #expect(throws: DatabaseError.self) {
            _ = try await connection.bulkLoad(into: RelationalObjectRef(database: "", schema: "dbo", name: "t"), columns: [SQLServerBulkColumn(name: "a", typeName: "int")],
                                              rows: AsyncThrowingStream { $0.finish() }, options: SQLServerBulkLoadOptions())
        }
        #expect(!server.batches.contains("UPDATE t SET a = 1") && server.requests.map(\.procedure) == ["", "sys.sp_who"])
        await connection.close()
        await session.disconnect()
    }

    @Test("A pooled connection that a run moved to another database is reset before it’s lent again, and the reset brings back its database: catches pooled work running in the wrong database")
    func poolResets() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in request.sql == "USE other" ? [.useDatabase("other")] : [.rows([.init("db", "nvarchar(128)")], [[request.database]])] }
        }
        defer { server.stop() }
        let session = try await connect(server, database: "shop")
        let moved = try await ClientEvents.all(session.run("USE other", parameters: [], in: "shop", options: RelationalExecuteOptions()))
        #expect(moved.contains(.databaseChanged("other")))
        let result = try await session.query("SELECT DB_NAME()", in: "shop")
        #expect(result.rows == [["shop"]] && server.events.contains(.reset))
        await session.disconnect()
    }

    @Test("Test Connection reports its steps, and a refused password fails the sign-in step with a sentence: catches a step left running")
    func testConnection() async throws {
        let server = try await ScriptedTDSServer.start()
        defer { server.stop() }
        let log = ClientStepLog()
        let result = try await SQLServerConnector.scripted().test(server.profile(), secrets: server.secrets) { log.record($0) }
        #expect(result.serverDescription == "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit)" && result.tlsVersion == nil)
        #expect(result.databases == ["master", "model", "msdb", "shop", "tempdb"])
        #expect(log.all.filter { $0.outcome != .running }.map(\.kind) == [.tunneling, .resolving, .connecting, .authenticating, .discovering, .serverVersion, .listingDatabases])
        #expect(log.outcome(.connecting)?.detail == "Connected to 127.0.0.1:\(server.port) without encryption.")
        let failed = ClientStepLog()
        await #expect(throws: DatabaseError.self) {
            _ = try await SQLServerConnector.scripted().test(server.profile(), secrets: ConnectionSecrets(password: "wrong")) { failed.record($0) }
        }
        #expect(failed.outcome(.authenticating)?.outcome == .failed)
        #expect(failed.outcome(.authenticating)?.detail.contains("user name or password is wrong") == true)
    }

    @Test("Settings that can’t work fail before anything is sent: catches a connection attempt with no host or user")
    func settingsProblems() async throws {
        let connector = SQLServerConnector.scripted()
        await #expect(throws: DatabaseError.self) { _ = try await connector.connect(SQLServerProfile(host: " ", authentication: .sqlLogin(user: "sa")), secrets: ConnectionSecrets()) }
        await #expect(throws: DatabaseError.self) { _ = try await connector.connect(SQLServerProfile(host: "db", authentication: .sqlLogin(user: "")), secrets: ConnectionSecrets()) }
        do {
            _ = try await connector.connect(SQLServerProfile(host: "db", instanceName: "SQLEXPRESS", authentication: .sqlLogin(user: "sa")), secrets: ConnectionSecrets())
            Issue.record("A named instance without a port connected.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("SQL Server Browser") == true)
        }
    }

    @Test("A bulk load learns the table’s columns, names them in INSERT BULK and sends its rows as the server reads them: catches rows the server can’t parse")
    func bulkLoad() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in
                request.sql.hasPrefix("SELECT TOP (0)") ? [.rows([.init("id", "int"), .init("name", "nvarchar(20)"), .init("price", "decimal(10,2)")], [])] : []
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let loaded = try await connection.bulkLoad(
            into: RelationalObjectRef(database: "shop", schema: "dbo", name: "pets"),
            columns: [SQLServerBulkColumn(name: "id", typeName: "int", isNullable: false), SQLServerBulkColumn(name: "name", typeName: "nvarchar(20)"),
                      SQLServerBulkColumn(name: "price", typeName: "decimal(10,2)")],
            rows: AsyncThrowingStream { continuation in
                continuation.yield([["1", "Otis", "12.50"], ["2", nil, nil]])
                continuation.finish()
            }, options: SQLServerBulkLoadOptions(tableLock: true, batchSize: nil)
        )
        #expect(loaded == 2)
        #expect(server.events.contains(.bulkLoad(rows: [["1", "Otis", "12.50"], ["2", nil, nil]])))
        let statement = server.batches.first { $0.hasPrefix("INSERT BULK") }
        #expect(statement == "INSERT BULK [shop].[dbo].[pets] ([id] int, [name] nvarchar(20), [price] decimal(10,2)) WITH (TABLOCK, CHECK_CONSTRAINTS)")
        await connection.close()
        await session.disconnect()
    }

    @Test("A bulk load whose task is cancelled between its rows keeps none of them: catches part of a table loaded, committed and counted as all of it")
    func cancelledBulkLoad() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in request.sql.hasPrefix("SELECT TOP (0)") ? [.rows([.init("id", "int")], [])] : [] }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let chunks = LockedValue(0)
        let load = Task {
            try await connection.bulkLoad(
                into: RelationalObjectRef(database: "shop", schema: "dbo", name: "pets"), columns: [SQLServerBulkColumn(name: "id", typeName: "int", isNullable: false)],
                rows: AsyncThrowingStream(unfolding: {
                    let chunk = chunks.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    // Cancelled once the first rows went out, while the rest are still to come.
                    if chunk == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                    return chunk == 1 ? [["1"], ["2"]] : chunk == 2 ? [] : [["3"]]
                }), options: SQLServerBulkLoadOptions()
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await load.value }
        #expect(server.events.contains(.ignored) && !server.events.contains { if case .bulkLoad = $0 { true } else { false } })
        await connection.close()
        await session.disconnect()
    }

    @Test("A reset in a cancelled task, which can’t be sent, isn’t taken for one that was: catches a pooled connection lent in the database a batch moved it to")
    func cancelledReset() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in request.sql == "USE other" ? [.useDatabase("other")] : [] }
        }
        defer { server.stop() }
        let session = try await connect(server, database: "shop")
        let connection = try #require(try await session.openConnection(database: "shop") as? TDSClientConnection)
        _ = try await connection.execute("USE other")
        #expect(connection.needsReset)
        let reset = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await connection.reset()
        }
        await #expect(throws: CancellationError.self) { try await reset.value }
        #expect(connection.needsReset && !server.events.contains(.reset))
        try await connection.reset()
        #expect(!connection.needsReset && server.events.contains(.reset))
        await connection.close()
        await session.disconnect()
    }

    @Test("Strict encryption starts TLS first and signs in with TDS 8.0, checking the pinned certificate: catches a strict login sent as TDS 7.4")
    func strict() async throws {
        let server = try await ScriptedTDSServer.start { $0.strict = true }
        defer { server.stop() }
        let session = try await connect(server)
        #expect(session.server.isEncrypted && session.server.tdsVersion == "8.0")
        #expect(server.logins.first?.tdsVersion == TDSLogin.tds80)
        await session.disconnect()
        let unpinned = server.profile { $0.serverCertificate = nil }
        await #expect(throws: DatabaseError.self) { _ = try await SQLServerConnector.scripted().connect(unpinned, secrets: server.secrets) }
    }

    @Test("Client statistics count each run’s packets, bytes, round trips and rows: catches counters that never move")
    func statistics() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in [.rows([.init("a", "int")], (1...5).map { [String($0)] }), .count(2)] }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(database: nil)
        let before = await connection.clientStatistics
        _ = try await connection.execute("SELECT a FROM t; UPDATE t SET a = 1")
        let delta = await connection.clientStatistics.since(before)
        #expect(delta.roundTrips == 1 && delta.packetsSent == 1 && delta.packetsReceived == 1 && delta.bytesSent > 22 && delta.bytesReceived > 50)
        #expect(delta.selectStatements == 1 && delta.rowsSelected == 5 && delta.changeStatements == 1 && delta.rowsChanged == 2)
        await connection.close()
        await session.disconnect()
    }

    @Test("A connection the server drops fails its next run with a sentence, and the pool opens a new one: catches a dead pooled connection lent forever")
    func droppedConnections() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in [.rows([.init("a", "int")], [["1"]])] }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let pools = try #require(session as? TDSClientSession).pools
        let connection = try await session.openConnection(database: nil)
        server.dropConnections()
        // The pool knows of the drop once its connection's reader has heard it, however long that takes on a busy Mac.
        #expect(try await Live.eventually {
            for pool in pools where await pool.hasOpenConnection { return false }
            return true
        }, "The pool never heard the server drop its connection.")
        await #expect(throws: DatabaseError.self) { _ = try await connection.execute("SELECT 1") }
        #expect(try await session.query("SELECT 1", in: session.defaultDatabase).rows == [["1"]])
        await session.disconnect()
    }

    @Test("A connection through an SSH tunnel reaches the server through the tunnel’s channel, and Test Connection says so: catches a stream opened to the host directly")
    func sshTunnel() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.respond = { _ in [.rows([.init("a", "int")], [["1"]])] }
        }
        defer { server.stop() }
        let targetPort = server.port
        let behavior = SSHHarness.behavior { behavior in
            behavior.targets = { host, port in host == "db.internal" && port == 1433 ? PGBridgeTarget(port: targetPort) : nil }
        }
        let started = LockedValue<[TestSSHServer]>([])
        var connector = SQLServerConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        connector.readOnlyRefusal = SQLServerLive.simpleRefusal
        connector.sshStreamOpener = { _, _, _, _ in
            let (sshServer, stream) = TestSSHServer.start(behavior)
            started.withLock { $0.append(sshServer) }
            return stream
        }
        var profile = server.profile()
        profile.host = "db.internal"
        profile.port = 1433
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        var secrets = server.secrets
        secrets.sshPassword = SSHHarness.password
        let steps = ClientStepLog()
        _ = try await connector.test(profile, secrets: secrets) { steps.record($0) }
        #expect(steps.outcome(.tunneling)?.detail.hasPrefix("Signed in to bastion.example.com as deploy") == true)
        #expect(steps.outcome(.connecting)?.detail == "Connected to db.internal:1433 without encryption.")
        let session = try await connector.connect(profile, secrets: secrets)
        #expect(try await session.query("SELECT a", in: session.defaultDatabase).rows == [["1"]])
        await session.disconnect()
    }
}
