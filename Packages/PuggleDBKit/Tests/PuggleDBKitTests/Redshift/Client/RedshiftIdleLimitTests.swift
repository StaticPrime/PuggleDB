import Foundation
import Testing
@testable import PuggleDBKit

/// What the client does when Redshift ends a session that sat idle too long, as the local Redshift stand-in does: FATAL
/// 57P05 for an idle session (the user's SESSION TIMEOUT, else the cluster's or workgroup's limit) and 25P03 for one
/// idle in a transaction, each followed by the end of the connection. The connection's next run fails as a lost
/// connection in Redshift's words, which a console takes as its cue to connect anew on its next run (and to say an open
/// transaction is gone), and a pooled connection Redshift ended is closed instead of lent again: one the client knows
/// ended isn't lent, and one that sat unused is asked first, so one ended as it's lent, its FATAL not read yet, or one
/// gone silent is replaced before anything of the caller's is sent.
@Suite("Redshift sessions ended for sitting idle", .timeLimit(.minutes(1)))
struct RedshiftIdleLimitTests {
    static let idleSession = "terminating connection due to idle-session timeout"
    static let idleTransaction = "terminating connection due to idle-in-transaction timeout"

    /// The message of the lost connection a run fails with; nil when it fails otherwise or doesn't fail.
    static func lostConnection(_ connection: any RedshiftConnection) async -> String? {
        do {
            _ = try await connection.execute("SELECT 1")
            return nil
        } catch let error as DatabaseError where error.isConnectionFailure {
            if case .connection(let message) = error { return message }
            return nil
        } catch {
            return nil
        }
    }

    @Test("A connection of its own that Redshift ended for sitting idle (57P05) fails its next run as a lost connection, in Redshift's words, and a new one runs")
    func idleSession() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let session = try await RedshiftClientTests.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        server.terminate(processID: connection.processID, code: "57P05", message: Self.idleSession)
        try await RedshiftClientTests.until { server.openSessions == 1 }
        #expect(await Self.lostConnection(connection) == "127.0.0.1:\(server.port) ended the connection: \(Self.idleSession).")
        await connection.close()
        let again = try await session.openRedshiftConnection(to: "dev")
        #expect(try await again.execute("SELECT 1").first?.rows == [["1"]])
        await again.close()
        await session.disconnect()
    }

    @Test("A connection Redshift ended while it sat idle in a transaction (25P03) fails its next run as a lost connection, in Redshift's words")
    func idleTransaction() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { sql, _ in sql == "BEGIN" ? .command("BEGIN") : .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await RedshiftClientTests.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        _ = try await connection.execute("BEGIN")
        #expect(await connection.transactionStatus == .inTransaction)
        server.terminate(processID: connection.processID, code: "25P03", message: Self.idleTransaction)
        try await RedshiftClientTests.until { server.openSessions == 1 }
        #expect(await Self.lostConnection(connection) == "127.0.0.1:\(server.port) ended the connection: \(Self.idleTransaction).")
        await connection.close()
        await session.disconnect()
    }

    @Test("A pooled connection Redshift ended for sitting idle isn't lent again: the next read signs in anew and runs")
    func idlePooledConnection() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let session = try await RedshiftClientTests.session(server)
        let pooled = try await session.withClientConnection(to: "dev") { $0.wire }
        let startups = server.startups.count
        server.terminate(processID: pooled.processID, code: "57P05", message: Self.idleSession)
        // Once the client has read Redshift's FATAL, it knows the connection ended. The server closing its end says
        // nothing of that: its FATAL may still be on its way.
        try await RedshiftClientTests.until { !pooled.isUsable }
        #expect(try await session.query("SELECT 1", in: "dev").rows == [["1"]])
        #expect(server.startups.count == startups + 1)
        await session.disconnect()
    }

    @Test("A pooled connection Redshift ends just before it's lent again, the FATAL sent then, is asked first or known to have ended, and replaced: the read signs in anew and is sent once, on the new session")
    func endedJustBeforeLend() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        var connector = RedshiftConnector.scripted()
        // Every pooled connection is asked before it's lent, however briefly it sat.
        connector.checkAfterIdle = .zero
        let session = try await RedshiftClientTests.session(server, connector: connector)
        let pooled = try await session.withClientConnection(to: "dev") { $0.wire }
        let startups = server.startups.count
        let queries = server.queries.count
        // The FATAL goes out now and the read asks for a connection at once, whether the client has read it yet or not.
        server.terminate(processID: pooled.processID, code: "57P05", message: Self.idleSession)
        #expect(try await session.query("SELECT 1", in: "dev").rows == [["1"]])
        #expect(server.startups.count == startups + 1)
        #expect(Array(server.queries.dropFirst(queries)) == ["SELECT 1"])
        #expect(!pooled.isUsable)
        await session.disconnect()
    }

    @Test("A pooled connection Redshift ends as it's lent, its FATAL reaching the client only once the client has sent something, is asked first and replaced: the read signs in anew and is sent once, on the new session")
    func endedAsLent() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        var connector = RedshiftConnector.scripted()
        connector.checkAfterIdle = .zero
        let session = try await RedshiftClientTests.session(server, connector: connector)
        let pooled = try await session.withClientConnection(to: "dev") { $0.wire }
        let startups = server.startups.count
        let queries = server.queries.count
        // The FATAL comes in place of an answer to whatever the client sends next, so the client can't have read it
        // before it lends the connection: the read itself would fail on it, were the connection not asked first.
        server.endOnNextMessage(processID: pooled.processID, code: "57P05", message: Self.idleSession)
        #expect(pooled.isReusable)
        #expect(try await session.query("SELECT 1", in: "dev").rows == [["1"]])
        #expect(server.startups.count == startups + 1)
        #expect(Array(server.queries.dropFirst(queries)) == ["SELECT 1"])
        #expect(!pooled.isUsable)
        await session.disconnect()
    }

    @Test("A pooled connection that stopped answering, as one does once the network under it went away, is asked before it's lent, closed when no answer comes in time, and replaced: the read runs on a new session")
    func silentPooledConnection() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        var connector = RedshiftConnector.scripted()
        connector.checkAfterIdle = .milliseconds(200)
        connector.checkLimit = .seconds(2)
        let session = try await RedshiftClientTests.session(server, connector: connector)
        let pooled = try await session.withClientConnection(to: "dev") { $0.wire }
        let startups = server.startups.count
        let queries = server.queries.count
        // Unused for longer than checkAfterIdle, so it's asked; a new connection, just signed in, isn't.
        try await Task.sleep(for: .milliseconds(300))
        server.silence(processID: pooled.processID)
        #expect(try await session.query("SELECT 1", in: "dev").rows == [["1"]])
        #expect(server.startups.count == startups + 1)
        #expect(Array(server.queries.dropFirst(queries)) == ["SELECT 1"])
        #expect(!pooled.isUsable)
        await session.disconnect()
    }
}
