import Foundation
import Testing
@testable import PuggleDBKit

@Suite("MySQL client runs", .timeLimit(.minutes(1)))
struct MySQLClientRunTests {
    private static let people = ScriptedMySQLReply.rows(
        columns: [.int("id"), .varchar("name"), .decimal("balance", precision: 10, scale: 2), .datetime("seen", fractionalDigits: 3), .blob("photo")],
        rows: [["1", "Ada", "12.50", "2026-12-01 10:20:30.125", "0xCAFE"], ["2", nil, "-0.01", "2026-01-02 03:04:05.000", nil]]
    )

    @Test("A query’s rows, columns and summary come back from text rows, with NULLs and binary values: catches a misread result")
    func textResults() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { $0.sql == "SELECT * FROM people" ? Self.people : .ok() } }
        defer { server.stop() }
        let session = try await server.session()
        let result = try await session.query("SELECT * FROM people", in: "")
        #expect(result.columns.map(\.name) == ["id", "name", "balance", "seen", "photo"])
        #expect(result.columns.map(\.type.category) == [.integer, .text, .decimal, .timestamp, .binary])
        #expect(result.columns[0].origin == RelationalColumnOrigin(object: RelationalObjectRef(database: "pugshop", schema: "", name: "t"), column: "id"))
        #expect(result.rows == [["1", "Ada", "12.50", "2026-12-01 10:20:30.125", "0xCAFE"], ["2", nil, "-0.01", "2026-01-02 03:04:05.000", nil]])
        #expect(result.summary == "2 rows in set")
        #expect(result.rowsAffected == 2)
        await session.disconnect()
    }

    @Test("A run with parameters is prepared: values go as strings, NULL in the bitmap, binary as bytes, and binary rows read as text rows do: catches broken prepared statements")
    func preparedStatements() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { request in request.sql.hasPrefix("SELECT") ? Self.people : .ok(affectedRows: 1) } }
        defer { server.stop() }
        let session = try await server.session()
        let rows = try await session.query("SELECT * FROM people WHERE id > ? AND name <> ?",
                                           parameters: [RelationalParameter(value: "0"), RelationalParameter(value: "it’s")], in: "")
        #expect(rows.rows == [["1", "Ada", "12.50", "2026-12-01 10:20:30.125", "0xCAFE"], ["2", nil, "-0.01", "2026-01-02 03:04:05.000", nil]])
        let blob = RelationalColumnType(name: "blob", category: .binary)
        _ = try await session.execute("INSERT INTO people VALUES (?, ?, ?)",
                                      parameters: [RelationalParameter(value: "3"), RelationalParameter(value: nil), RelationalParameter(value: "0x00FF", type: blob)],
                                      in: "")
        let insert = try #require(server.scriptedRequests.last)
        #expect(insert.isPrepared)
        #expect(insert.parameters == ["3", nil, "0x00FF"])
        #expect(insert.parameterTypes == [.varString, .null, .blob])
        #expect(server.events.contains { if case .closeStatement = $0 { true } else { false } }, "every prepared statement is closed")
        await #expect {
            _ = try await session.execute("SELECT ?", parameters: [RelationalParameter(value: "1"), RelationalParameter(value: "2")], in: "")
        } throws: { error in
            (error as? any RelationalServerError)?.serverMessage.number == 2034
        }
        await session.disconnect()
    }

    @Test("Several results come back in order, each with its own columns, then the final count, from servers with and without EOF packets: catches a run that stops after the first result")
    func severalResults() async throws {
        for deprecatesEOF in [true, false] {
            let server = try await ScriptedMySQLServer.start { settings in
                settings.deprecatesEOF = deprecatesEOF
                settings.respond = { _ in .results([.text(["a"], [["1"]]), .text(["b", "c"], [["2", "3"], ["4", "5"]]), .ok(affectedRows: 0)]) }
            }
            defer { server.stop() }
            let session = try await server.session()
            for parameters in [[], [RelationalParameter(value: "x")]] {
                let results = try await session.execute(parameters.isEmpty ? "CALL two()" : "CALL two(?)", parameters: parameters, in: "")
                #expect(results.count == 3, "EOF packets: \(!deprecatesEOF), prepared: \(!parameters.isEmpty)")
                #expect(results.first?.rows == [["1"]])
                #expect(results.dropFirst().first?.rows == [["2", "3"], ["4", "5"]])
                #expect(results.last?.hasResultSet == false)
            }
            await session.disconnect()
        }
    }

    @Test("A server’s error is a message in the stream and a thrown error when gathered, and the connection goes on: catches an error that breaks the connection")
    func errors() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                request.sql == "bad" ? .error(1064, "You have an error in your SQL syntax", sqlState: "42000") : .text(["v"], [["ok"]])
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        var messages: [RelationalMessage] = []
        for try await event in connection.run("bad") {
            if case .message(let message) = event { messages.append(message) }
        }
        #expect(messages.map(\.number) == [1064])
        #expect(messages.first?.code == "42000")
        #expect(messages.first?.severity == .error)
        #expect(try await connection.query("good").rows == [["ok"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("LOAD DATA LOCAL INFILE sends only the provider’s file for the name it accepts, and refuses other names and requests without a provider: catches a file sent that wasn’t chosen")
    func localFiles() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                if request.sql.contains("'chosen.csv'") { return .localFile(name: "chosen.csv") }
                if request.sql.contains("'/etc/passwd'") { return .localFile(name: "/etc/passwd") }
                return .ok()
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        await connection.setLocalFileProvider { name in
            guard name == "chosen.csv" else { throw DatabaseError.invalidWrite(message: "PuggleDB sends only the file it chose.") }
            return AsyncThrowingStream { continuation in
                continuation.yield(Data("1,a\n2,b\n".utf8))
                continuation.yield(Data(repeating: UInt8(ascii: "x"), count: 300_000) + Data("\n".utf8))
                continuation.finish()
            }
        }
        let loaded = try await connection.execute("LOAD DATA LOCAL INFILE 'chosen.csv' INTO TABLE t")
        #expect(loaded.last?.rowsAffected == 3)
        let sent = server.events.compactMap { if case .localFile(let name, let bytes) = $0 { (name, bytes.count) } else { nil } }
        #expect(sent.first?.0 == "chosen.csv")
        #expect(sent.first?.1 == 8 + 300_001)
        await #expect {
            _ = try await connection.execute("LOAD DATA LOCAL INFILE '/etc/passwd' INTO TABLE t")
        } throws: { error in
            guard let error = error as? any RelationalServerError else { return false }
            return error.serverMessage.number == 2068 && error.serverMessage.message.contains("/etc/passwd")
        }
        #expect(server.events.contains(.localFile(name: "/etc/passwd", bytes: [])), "an empty file went instead")
        await connection.setLocalFileProvider(nil)
        await #expect(throws: (any Error).self) { _ = try await connection.execute("LOAD DATA LOCAL INFILE 'chosen.csv' INTO TABLE t") }
        await connection.close()
        await session.disconnect()
    }

    @Test("Warnings show after a statement when the connection fetches them, and not otherwise: catches warnings lost or always fetched")
    func warnings() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.warnings = [ScriptedMySQLWarning(level: "Warning", code: 1292, message: "Truncated incorrect INTEGER value: 'abc'"),
                                 ScriptedMySQLWarning(level: "Note", code: 1051, message: "Unknown table 'x'")]
            settings.respond = { _ in .ok(affectedRows: 1, warnings: 2) }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        await connection.setFetchesWarnings(true)
        var messages: [RelationalMessage] = []
        for try await event in connection.run("UPDATE t SET n = 'abc'") {
            if case .message(let message) = event { messages.append(message) }
        }
        #expect(messages.map(\.severity) == [.warning, .notice])
        #expect(messages.map(\.number) == [1292, 1051])
        let fetches = server.queries.filter { $0 == "SHOW WARNINGS" }.count
        await connection.setFetchesWarnings(false)
        _ = try await connection.execute("UPDATE t SET n = 'abc'")
        #expect(server.queries.filter { $0 == "SHOW WARNINGS" }.count == fetches)
        await connection.close()
        await session.disconnect()
    }

    @Test("Cancelling stops the statement with KILL QUERY on a side connection and the connection goes on: catches a cancel that hangs or kills the wrong connection")
    func cancel() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in request.sql == "slow" ? .delay(.seconds(30), then: .ok()) : .text(["v"], [["after"]]) }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        let started = ContinuousClock.now
        let task = Task { try await connection.execute("slow") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(started.duration(to: .now) < .seconds(10))
        #expect(server.events.contains(.kill(connection.connectionID)))
        let killer = server.requests.first { $0.sql == "KILL QUERY \(connection.connectionID)" }
        #expect(killer != nil)
        #expect(killer?.connectionID != connection.connectionID, "KILL QUERY goes on its own connection")
        #expect(try await connection.query("next").rows == [["after"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("A statement past its time limit is stopped and throws a timeout, the profile’s limit too: catches a limit that’s ignored")
    func timeouts() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in request.sql == "slow" ? .delay(.seconds(30), then: .ok()) : .text(["v"], [["fine"]]) }
        }
        defer { server.stop() }
        let session = try await server.session()
        await #expect {
            _ = try await session.execute("slow", parameters: [], in: "", options: RelationalExecuteOptions(timeout: .milliseconds(500)))
        } throws: { error in
            (error as? MySQLServerError)?.isTimeout == true
        }
        #expect(try await session.query("fast", in: "").rows == [["fine"]])
        await session.disconnect()
        let limited = try await server.session { $0.commandTimeoutSeconds = 1 }
        await #expect {
            _ = try await limited.execute("slow", in: "")
        } throws: { error in
            (error as? MySQLServerError)?.isTimeout == true
        }
        await limited.disconnect()
    }

    @Test("maxRows keeps the first rows and counts them all, and maxValueLength cuts long values and marks them: catches a whole result kept")
    func limits() async throws {
        let rows = (1...50).map { [String($0), String(repeating: "x", count: 100)] }
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .rows(columns: [.int("n"), .text("long")], rows: rows) } }
        defer { server.stop() }
        let session = try await server.session()
        let result = try await session.execute("SELECT", parameters: [], in: "", options: RelationalExecuteOptions(maxRows: 10, maxValueLength: 5))
        #expect(result.last?.rows.count == 10)
        #expect(result.last?.rowsAffected == 50)
        #expect(result.last?.isCut == true)
        #expect(result.last?.rows.first == ["1", "xxxxx"])
        #expect(result.last?.truncatedCells.contains(RelationalCellIndex(row: 0, column: 1)) == true)
        #expect(result.last?.truncatedCells.contains(RelationalCellIndex(row: 0, column: 0)) == false)
        await session.disconnect()
    }

    @Test("A read-only connection refuses writes before sending them, but runs reads and its own queries: catches a write that reaches the server")
    func readOnly() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.readOnlyRefusal = { sql, _ in sql.uppercased().hasPrefix("UPDATE") ? "This connection is read-only, so it can’t run UPDATE." : nil }
        let session = try await server.session(connector: connector) { $0.isReadOnly = true }
        #expect(session.isReadOnly)
        await #expect(throws: DatabaseError.invalidWrite(message: "This connection is read-only, so it can’t run UPDATE.")) {
            _ = try await session.execute("UPDATE t SET a = 1", in: "")
        }
        #expect(!server.queries.contains("UPDATE t SET a = 1"))
        #expect(server.queries.contains(MySQLClientSignInTests.setUp + ", transaction_read_only = ON"), "the server refuses writes too, stored functions’ included")
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        await session.disconnect()
    }

    @Test("USE reports the new database, and a pooled connection left in another database goes back to its own before it’s lent again: catches a pool that lends the wrong database")
    func databasesAndPools() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.poolSize = 1
        let session = try await server.session(database: "pugshop", connector: connector)
        let changed = try await session.withConnection(to: "pugshop") { connection in
            var name: String?
            for try await event in connection.run("USE mysql") {
                if case .databaseChanged(let database) = event { name = database }
            }
            return name
        }
        #expect(changed == "mysql")
        let initDBs = server.events.filter { $0 == .command(MySQLCommand.initDB.rawValue) }.count
        let current = try await session.withConnection(to: "pugshop") { connection in
            await (connection as! MySQLClientConnection).currentDatabase
        }
        #expect(current == "pugshop")
        #expect(server.events.filter { $0 == .command(MySQLCommand.initDB.rawValue) }.count == initDBs + 1)
        #expect(server.acceptedConnections == 1, "the one pooled connection was reused")
        let databases = try await session.databases()
        #expect(databases.map(\.name) == ["information_schema", "mysql", "performance_schema", "pugshop", "sys"])
        #expect(databases.filter(\.isSystem).map(\.name) == ["information_schema", "mysql", "performance_schema", "sys"])
        await session.disconnect()
    }

    @Test("A pooled connection left in a transaction isn’t lent again, and the transaction’s state is reported: catches a pool that lends an open transaction")
    func transactions() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.poolSize = 1
        let session = try await server.session(connector: connector)
        let status = try await session.withConnection(to: "") { connection in
            var statuses: [RelationalTransactionStatus] = []
            for try await event in connection.run("BEGIN") {
                if case .transactionStatus(let status) = event { statuses.append(status) }
            }
            return statuses
        }
        #expect(status == [.inTransaction])
        let accepted = server.acceptedConnections
        _ = try await session.query("SELECT 1", in: "")
        #expect(server.acceptedConnections == accepted + 1, "the connection left in a transaction was closed, not lent")
        await session.disconnect()
    }

    @Test("A connection the server ends while it sits in the pool is never lent again: catches a dead connection handed out")
    func serverEndsIdleConnection() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let session = try await server.session()
        _ = try await session.query("SELECT 1", in: "")
        let first = try #require(server.signIns.compactMap { if case .signIn(_, _, _, _, _, let id) = $0 { id } else { nil } }.first)
        server.end(connectionID: first, with: ScriptedMySQLError(code: 4031, message: "The client was disconnected by the server because of inactivity."))
        // Once the client has heard of it, not only once the server has closed it.
        #expect(await MySQLClientTestSupport.eventually { await session.openConnectionIDs.isEmpty })
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        #expect(server.acceptedConnections == 2)
        await session.disconnect()
    }

    @Test("A connection the server ends with an error is given up at the error, though its close isn’t heard: catches a dead connection lent again while PuggleDB waits for the close")
    func serverEndsWithoutClose() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let session = try await server.session()
        _ = try await session.query("SELECT 1", in: "")
        let first = try #require(server.signIns.compactMap { if case .signIn(_, _, _, _, _, let id) = $0 { id } else { nil } }.first)
        server.end(connectionID: first, with: ScriptedMySQLError(code: 4031, message: "The client was disconnected by the server because of inactivity."),
                   closing: false)
        #expect(await MySQLClientTestSupport.eventually(within: .seconds(5)) { await session.openConnectionIDs.isEmpty })
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        #expect(server.acceptedConnections == 2)
        await session.disconnect()
    }

    @Test("Through an SSH tunnel the tunnel opens first, every connection (KILL QUERY’s side connection too) goes through it, and disconnecting closes it: catches a connection that skips the tunnel")
    func tunnel() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in request.sql == "slow" ? .delay(.seconds(30), then: .ok()) : .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        var behavior = SSHHarness.behavior()
        behavior.targets = { host, port in
            HostAddress(host: host, port: port).displayString == "db.internal:3306" ? MySQLBridgeTarget(port: server.port) : nil
        }
        let finalBehavior = behavior
        let started = LockedValue<[TestSSHServer]>([])
        var connector = MySQLConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        connector.sshStreamOpener = { _, _, _, _ in
            let (sshServer, stream) = TestSSHServer.start(finalBehavior)
            started.withLock { $0.append(sshServer) }
            return stream
        }
        var profile = server.profile()
        profile.host = "db.internal"
        profile.port = nil
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        let secrets = ConnectionSecrets(password: ScriptedMySQLServer.password, sshPassword: SSHHarness.password)
        let steps = MySQLStepRecorder()
        _ = try await connector.test(profile, secrets: secrets, progress: steps.progress)
        #expect(steps.all.first == ConnectionTestStep(kind: .tunneling, outcome: .running, detail: "Connecting to bastion.example.com:22…"))
        #expect(steps.last(.tunneling)?.detail.hasPrefix("Signed in to bastion.example.com as deploy, host key SHA256:") == true)
        #expect(steps.last(.connecting)?.detail == "Connected to db.internal:3306 without TLS.")

        let session = try await connector.connect(profile, secrets: secrets)
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        let task = Task { try await connection.execute("slow") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(server.events.contains(.kill(connection.connectionID)))
        #expect(try await connection.query("after").rows == [["1"]])
        let tunnel = try #require((session as? MySQLClientSession)?.tunnel)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
    }

    @Test("Dropping a stream part way reads the rest of the response, so the connection goes on: catches a connection left out of step")
    func droppedStream() async throws {
        let rows = (1...5_000).map { [String($0)] }
        let server = try await ScriptedMySQLServer.start { $0.respond = { request in request.sql == "big" ? .rows(columns: [.int("n")], rows: rows) : .text(["v"], [["next"]]) } }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        var seen = 0
        for try await event in connection.run("big") {
            if case .rows(let batch) = event {
                seen += batch.rows.count
                break
            }
        }
        #expect(seen > 0)
        #expect(try await connection.query("after").rows == [["next"]])
        await connection.close()
        await session.disconnect()
    }
}
