import Foundation
import Testing
@testable import PuggleDBKit

/// What a run ends as: what the server answered, whatever was asked of it meanwhile; and what it leaves behind for the
/// connection’s next run.
@Suite("MySQL run outcomes", .timeLimit(.minutes(1)))
struct MySQLRunOutcomeTests {
    /// Waits until the server has received `sql`.
    private static func received(_ sql: String, on server: ScriptedMySQLServer) async {
        _ = await MySQLClientTestSupport.eventually {
            server.events.contains { event in
                switch event {
                case .query(let text), .prepare(let text): text == sql
                default: false
                }
            }
        }
    }

    private static func pings(_ server: ScriptedMySQLServer) -> Int {
        server.events.filter { $0 == .command(MySQLCommand.ping.rawValue) }.count
    }

    // MARK: Stops that come too late

    @Test("An UPDATE the server finished before the stop reached it keeps its count, whether the connection or its task was stopped: catches 7 changed rows reported as cancelled, and changed again",
          arguments: [false, true])
    func answeredAfterAStop(cancelsTask: Bool) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.killDelay = .milliseconds(900)
            settings.respond = { $0.sql == "slow update" ? .delay(.milliseconds(500), then: .ok(affectedRows: 7)) : .text(["v"], [["after"]]) }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        let run = Task { try await connection.execute("slow update") }
        await Self.received("slow update", on: server)
        if cancelsTask { run.cancel() } else { await connection.cancel() }
        #expect(try await run.value.last?.rowsAffected == 7)
        #expect(try await connection.query("SELECT 1").rows == [["after"]])
        await session.disconnect()
    }

    @Test("A COMMIT the server answers past its time limit counts as committed: catches a committed transaction reported as timed out")
    func committedPastItsLimit() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.killRefusal = ScriptedMySQLError(code: 1095, message: "You are not owner of thread 100")
            settings.respond = { $0.sql == "slow commit" ? .delay(.milliseconds(1_200), then: .ok()) : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        _ = try await session.execute("slow commit", parameters: [], in: "", options: RelationalExecuteOptions(timeout: .milliseconds(300)))
        await session.disconnect()
    }

    @Test("A query whose rows were dropped for a stop ends as stopped though the server finished it, and an error the server sent for its own reason is reported: catches a result missing its rows, or a failed INSERT shown as cancelled")
    func droppedRowsAndErrors() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.killDelay = .milliseconds(900)
            settings.respond = { request in
                switch request.sql {
                case "slow select": .delay(.milliseconds(500), then: .text(["v"], [["1"], ["2"]]))
                case "slow insert": .delay(.milliseconds(500), then: .error(1062, "Duplicate entry '1' for key 'PRIMARY'", sqlState: "23000"))
                default: .text(["v"], [["after"]])
                }
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        let select = Task { try await connection.execute("slow select") }
        await Self.received("slow select", on: server)
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await select.value }
        let insert = Task { try await connection.execute("slow insert") }
        await Self.received("slow insert", on: server)
        await connection.cancel()
        await #expect { _ = try await insert.value } throws: { ($0 as? RelationalStatementError)?.serverMessage.number == 1062 }
        #expect(try await connection.query("SELECT 1").rows == [["after"]])
        await session.disconnect()
    }

    @Test("A LOAD DATA stopped part way through its file ends the file only once the server was told to stop, and ends as stopped: catches part of a file kept as if it were all of it")
    func localFileCutShort() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.killDelay = .milliseconds(500)
            settings.respond = { $0.sql.hasPrefix("LOAD DATA") ? .localFile(name: "big.csv") : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        await connection.setLocalFileProvider { _ in
            AsyncThrowingStream { continuation in
                let feed = Task {
                    for line in 1...200 where !Task.isCancelled {
                        continuation.yield(Data("\(line)\n".utf8))
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in feed.cancel() }
            }
        }
        let sql = "LOAD DATA LOCAL INFILE 'big.csv' INTO TABLE t"
        let run = Task { try await connection.execute(sql) }
        await Self.received(sql, on: server)
        try await Task.sleep(for: .milliseconds(200))
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        let killed = server.events.firstIndex { if case .kill = $0 { true } else { false } }
        let ended = server.events.firstIndex { if case .localFile = $0 { true } else { false } }
        #expect(killed != nil && ended != nil && killed! < ended!)
        await session.disconnect()
    }

    @Test("A LOAD DATA stopped part way whose statement the server can’t be told to stop, as when no side connection signs in or KILL QUERY is refused, closes the connection without ending the file, saying so: catches part of a file kept because it was ended all the same",
          arguments: [false, true])
    func localFileUnstopped(killRefused: Bool) async throws {
        let refusesSignIns = LockedValue(false)
        let server = try await ScriptedMySQLServer.start { settings in
            if killRefused {
                settings.killRefusal = ScriptedMySQLError(code: 1095, message: "You are not owner of thread")
            } else {
                settings.signInRefusal = {
                    refusesSignIns.value ? ScriptedMySQLError(code: 1226, message: "User 'admin' has exceeded the 'max_user_connections' resource (current value: 2)") : nil
                }
            }
            settings.respond = { $0.sql.hasPrefix("LOAD DATA") ? .localFile(name: "big.csv") : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        await connection.setLocalFileProvider { _ in
            AsyncThrowingStream { continuation in
                let feed = Task {
                    for line in 1...200 where !Task.isCancelled {
                        continuation.yield(Data("\(line)\n".utf8))
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in feed.cancel() }
            }
        }
        let sql = "LOAD DATA LOCAL INFILE 'big.csv' INTO TABLE t"
        let run = Task { try await connection.execute(sql) }
        await Self.received(sql, on: server)
        try await Task.sleep(for: .milliseconds(200))
        refusesSignIns.set(true)
        await connection.cancel()
        let sentence = "PuggleDB couldn’t get KILL QUERY through to \(connection.place) to stop the statement loading “big.csv”, so it closed the connection "
            + "without ending the file. " + MySQLRunOperation.unendedFile
        await #expect(throws: DatabaseError.connection(message: sentence)) { _ = try await run.value }
        #expect(!server.events.contains { if case .localFile = $0 { true } else { false } }, "the file wasn’t ended")
        #expect(killRefused ? server.queries.contains("KILL QUERY \(connection.connectionID)") : server.events.contains(.refused(code: 1226)))
        await #expect(throws: DatabaseError.self) { _ = try await connection.query("SELECT 1") }
        await session.disconnect()
    }

    @Test("A LOAD DATA stopped part way where PuggleDB can’t be sure KILL QUERY would reach its connection, as behind something that numbers connections its own way, closes the connection without ending the file, after a time limit too, and says so and what the server keeps, never that the statement may run on: catches advice to stop a statement that can’t finish",
          arguments: [false, true])
    func localFileRefused(timeLimit: Bool) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.connectionNumber = { $0 + 1_000 }
            settings.respond = { $0.sql.hasPrefix("LOAD DATA") ? .localFile(name: "big.csv") : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        await connection.setLocalFileProvider { _ in
            AsyncThrowingStream { continuation in
                let feed = Task {
                    for line in 1...200 where !Task.isCancelled {
                        continuation.yield(Data("\(line)\n".utf8))
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in feed.cancel() }
            }
        }
        let accepted = server.acceptedConnections
        let sql = "LOAD DATA LOCAL INFILE 'big.csv' INTO TABLE t"
        let run = Task {
            try await connection.execute(sql, parameters: [], options: RelationalExecuteOptions(timeout: timeLimit ? .seconds(1) : nil))
        }
        await Self.received(sql, on: server)
        if !timeLimit {
            try await Task.sleep(for: .milliseconds(200))
            await connection.cancel()
        }
        let sentence = MySQLStopRefusal.renumbered.sentence(place: connection.place, loadingFile: "big.csv")
        #expect(sentence.contains("to stop the statement loading “big.csv”") && sentence.contains("without ending the file")
                && sentence.hasSuffix(MySQLRunOperation.unendedFile) && !sentence.contains("may still run"))
        await #expect(throws: DatabaseError.connection(message: (timeLimit ? "The statement ran longer than 1 second. " : "") + sentence)) {
            _ = try await run.value
        }
        #expect(!server.events.contains { if case .localFile = $0 { true } else { false } }, "the file wasn’t ended")
        #expect(server.acceptedConnections == accepted && !server.queries.contains { $0.hasPrefix("KILL") }, "no side connection, and no KILL QUERY")
        await #expect(throws: DatabaseError.self) { _ = try await connection.query("SELECT 1") }
        await session.disconnect()
    }

    @Test("A file whose reading fails part way closes the connection without ending it, and the sentence says what the server keeps: none of it in a table that takes transactions, the rows already loaded in one that doesn’t, such as a MyISAM table: catches a promise that the server kept none of it, whatever the table")
    func localFileReadFails() async throws {
        struct ReadFailure: LocalizedError {
            var errorDescription: String? { "the disk was taken away" }
        }
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { $0.sql.hasPrefix("LOAD DATA") ? .localFile(name: "big.csv") : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        await connection.setLocalFileProvider { _ in
            AsyncThrowingStream { continuation in
                continuation.yield(Data("1\n2\n".utf8))
                continuation.finish(throwing: ReadFailure())
            }
        }
        let sentence = "Reading the file “big.csv” failed part way (the disk was taken away), so PuggleDB closed the connection without ending the file. "
            + MySQLRunOperation.unendedFile
        await #expect(throws: DatabaseError.connection(message: sentence)) {
            _ = try await connection.execute("LOAD DATA LOCAL INFILE 'big.csv' INTO TABLE t")
        }
        #expect(MySQLRunOperation.unendedFile.contains("a table that takes transactions keeps none of the file")
                && MySQLRunOperation.unendedFile.contains("such as a MyISAM table, keeps the rows already loaded"))
        #expect(!server.events.contains { if case .localFile = $0 { true } else { false } }, "the file wasn’t ended")
        await #expect(throws: DatabaseError.self) { _ = try await connection.query("SELECT 1") }
        await session.disconnect()
    }

    // MARK: Time limits and preparing

    @Test("The time limit counts preparing a statement, which can wait for a lock, and a cancel stops it there: catches a limit that starts once the wait is over")
    func limitWhilePreparing() async throws {
        let server = try await ScriptedMySQLServer.start { $0.prepare = { $0.hasPrefix("UPDATE") ? .delay(.seconds(20)) : .columns([]) } }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        let started = ContinuousClock.now
        await #expect {
            _ = try await connection.execute("UPDATE t SET a = ?", parameters: [RelationalParameter(value: "1")],
                                             options: RelationalExecuteOptions(timeout: .milliseconds(400)))
        } throws: { ($0 as? MySQLServerError)?.isTimeout == true }
        #expect(started.duration(to: .now) < .seconds(10))
        let run = Task { try await connection.execute("UPDATE u SET a = ?", parameters: [RelationalParameter(value: "1")]) }
        await Self.received("UPDATE u SET a = ?", on: server)
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(!server.events.contains { if case .execute = $0 { true } else { false } }, "nothing ran")
        await session.disconnect()
    }

    // MARK: Transactions errors end

    @Test("A deadlock (1213) ends the transaction on this Mac too, after its error and without asking the server: catches rows committed one by one by an import that thinks its transaction is still open")
    func deadlock() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.rollsBackOn = [1213]
            settings.respond = { $0.sql.hasPrefix("UPDATE") ? .error(1213, "Deadlock found when trying to get lock; try restarting transaction", sqlState: "40001") : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        _ = try await connection.execute("BEGIN")
        #expect(await connection.transactionStatus == .inTransaction)
        var seen: [String] = []
        for try await event in connection.run("UPDATE t SET a = 1") {
            switch event {
            case .message(let message): seen.append("error \(message.number ?? 0)")
            case .transactionStatus(let status): seen.append("\(status)")
            default: break
            }
        }
        #expect(seen == ["error 1213", "idle"])
        #expect(await connection.transactionStatus == .idle)
        #expect(Self.pings(server) == 0)
        await session.disconnect()
    }

    @Test("Another error inside a transaction has the server asked whether it’s still open, as a lock wait timeout (1205) may or may not end it; outside one nothing is asked: catches a transaction that’s gone shown as open, or one that’s open shown as gone",
          arguments: [false, true])
    func lockWaitTimeout(rollsBack: Bool) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.rollsBackOn = rollsBack ? [1205] : []
            settings.respond = { $0.sql.hasPrefix("UPDATE") ? .error(1205, "Lock wait timeout exceeded; try restarting transaction") : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        await #expect(throws: RelationalStatementError.self) { _ = try await connection.execute("UPDATE t SET a = 1") }
        #expect(Self.pings(server) == 0)
        _ = try await connection.execute("BEGIN")
        await #expect(throws: RelationalStatementError.self) { _ = try await connection.execute("UPDATE t SET a = 1") }
        #expect(await connection.transactionStatus == (rollsBack ? .idle : .inTransaction))
        #expect(Self.pings(server) == 1)
        await session.disconnect()
    }

    // MARK: Pooled connections

    @Test("A refused statement whose reader stops at the error gives its pooled connection back in order: catches a new connection for every refused statement")
    func refusedStatements() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .error(1227, "Access denied; you need (at least one of) the PROCESS privilege(s) for this operation", sqlState: "42000") } }
        defer { server.stop() }
        let session = try await server.session()
        for _ in 0..<5 {
            await #expect(throws: RelationalStatementError.self) {
                try await session.withConnection(to: "") { connection in
                    _ = try await connection.stream("SHOW ENGINE INNODB STATUS", parameters: [], batchSize: 10, columns: { _ in }, rows: { _ in })
                }
            }
        }
        #expect(server.acceptedConnections == 1)
        await session.disconnect()
    }

    @Test("A refusal’s advice names the account signed in, as the server knows it: catches “GRANT … TO the account”, which nobody can run")
    func adviceNamesTheAccount() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .error(1227, "Access denied; you need (at least one of) the PROCESS privilege(s) for this operation", sqlState: "42000") } }
        defer { server.stop() }
        let session = try await server.session()
        var hint: String?
        do {
            _ = try await session.execute("SHOW ENGINE INNODB STATUS", in: "")
        } catch let error as any RelationalServerError {
            hint = error.serverMessage.hint
        }
        #expect(hint == "The account lacks PROCESS, which this statement needs. An administrator can grant it with GRANT PROCESS ON *.* TO `admin`@`%`.")
        await session.disconnect()
    }

    @Test("A pooled connection whose borrower was cancelled is reset before it’s lent again: catches a setting a cancelled task couldn’t put back, kept for the next borrower")
    func cancelledBorrower() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { $0.sql == "slow" ? .delay(.seconds(30), then: .ok()) : .ok() }
        }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "test")
        connector.poolSize = 1
        let session = try await server.session(connector: connector)
        let borrowed = Task {
            try await session.withConnection(to: "") { connection in
                _ = try await connection.execute("SET SESSION information_schema_stats_expiry = 0")
                do {
                    _ = try await connection.execute("slow")
                } catch {
                    _ = try? await connection.execute("SET SESSION information_schema_stats_expiry = DEFAULT")
                    throw error
                }
            }
        }
        await Self.received("slow", on: server)
        borrowed.cancel()
        await #expect(throws: CancellationError.self) { try await borrowed.value }
        _ = try await session.execute("next", in: "")
        let reset = server.events.firstIndex(of: .command(MySQLCommand.resetConnection.rawValue))
        let next = server.events.firstIndex(of: .query("next"))
        #expect(reset != nil && next != nil && reset! < next!)
        #expect(server.acceptedConnections == 2, "the pooled connection and the side connection of its stop")
        await session.disconnect()
    }
}
