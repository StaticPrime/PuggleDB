import Foundation
import Testing
import os
@testable import PuggleDBKit

/// One more connection that the server refuses while others of the session’s are open: against the scripted server, no
/// Docker.
@Suite("SQL Server session connections", .timeLimit(.minutes(1)))
struct SQLServerSessionConnectionsTests {
    /// How servers refuse one more connection: the server’s own limit, a logon trigger that counts a login’s connections,
    /// and Azure SQL Database’s limit of sessions.
    private static let refusals = [
        (17809, "Could not connect because the maximum number of '3' user connections has already been reached."),
        (17892, "Logon failed for login 'sa' due to trigger execution."),
        (10928, "Resource ID: 2. The session limit for the database is 30 and has been reached."),
    ]

    /// What opening one more connection threw, pooled (in a database without a pool yet) and of its own.
    private static func openOneMore(_ session: any SQLServerSession, in database: String) async -> [DatabaseError?] {
        var thrown: [DatabaseError?] = []
        do {
            _ = try await session.query("SELECT 1", in: database)
            thrown.append(nil)
        } catch {
            thrown.append(error as? DatabaseError)
        }
        do {
            let own = try await session.openConnection(database: database)
            await own.close()
            thrown.append(nil)
        } catch {
            thrown.append(error as? DatabaseError)
        }
        return thrown
    }

    @Test("One more connection the server refuses, pooled or of its own, isn’t a lost connection while others are open, and is one when none is: catches a full server closing every console and rolling back its transaction", arguments: refusals)
    func refusedConnection(number: Int, message: String) async throws {
        let refusing = OSAllocatedUnfairLock(initialState: false)
        let server = try await ScriptedTDSServer.start { settings in
            settings.loginRefusal = { refusing.withLock { $0 } ? (number, message) : nil }
            settings.respond = { request in request.sql == "BEGIN TRANSACTION" ? [.beginTransaction] : [.rows([.init("v", "int")], [["1"]])] }
        }
        defer { server.stop() }
        let session = try await SQLServerConnector.scripted().connect(server.profile(database: "shop"), secrets: server.secrets)
        let console = try await session.openConnection(database: "shop")
        _ = try await console.execute("BEGIN TRANSACTION")
        refusing.withLock { $0 = true }
        for refused in await Self.openOneMore(session, in: "tempdb") {
            #expect(refused?.isConnectionFailure == false)
            #expect(refused?.errorDescription?.contains(message) == true, "\(refused?.errorDescription ?? "")")
        }
        #expect(await console.transactionStatus == .inTransaction)
        #expect(try await console.query("SELECT 1").rows == [["1"]])
        #expect(try await session.query("SELECT 1", in: "shop").rows == [["1"]])
        // Once the server ends them all, a connection it doesn’t take is a lost one.
        server.dropConnections()
        #expect(try await Live.eventually {
            await Self.openOneMore(session, in: "model").allSatisfy { $0?.isConnectionFailure == true }
        })
        await session.disconnect()
    }

    @Test("A pooled connection the server has no room for waits, within the connect timeout, for one another caller has to come back, and fails at once when only the caller’s own could: catches a second read refused while the first is out, and a caller waiting for itself", arguments: refusals)
    func waitsForRoom(number: Int, message: String) async throws {
        let refusing = OSAllocatedUnfairLock(initialState: false)
        let server = try await ScriptedTDSServer.start { settings in
            settings.loginRefusal = { refusing.withLock { $0 } ? (number, message) : nil }
            settings.respond = { _ in [.rows([.init("v", "int")], [["1"]])] }
        }
        defer { server.stop() }
        // The connect timeout bounds the wait, and also every connect and refusal before it, which a busy Mac may take
        // seconds over: long enough for those, so only the wait is measured against it.
        let limit = Duration.seconds(10)
        let profile = server.profile(database: "shop") { $0.connectTimeoutSeconds = 10 }
        let session = try await SQLServerConnector.scripted().connect(profile, secrets: server.secrets) as! TDSClientSession
        refusing.withLock { $0 = true }
        let pool = try #require(session.pools.first { $0.database == "shop" })

        // Inside its own use of the pool’s only connection, a caller can’t wait for that one to come back.
        let nested = try await session.withConnection(to: "shop") { _ in
            let started = ContinuousClock.now
            let error = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "shop") }
            return (error?.errorDescription ?? "", started.duration(to: .now))
        }
        #expect(nested.0.contains(message), "\(nested.0)")
        #expect(nested.1 < limit / 2, "\(nested.1)")

        // Another caller’s read waits for it.
        let letGo = LockedValue(false)
        let first = Task { try await session.withConnection(to: "shop") { _ in while !letGo.value { try await Task.sleep(for: .milliseconds(20)) } } }
        #expect(try await Live.eventually { await pool.counts.lent == 1 })
        let asked = server.logins.count
        let second = Task { try await session.query("SELECT 1", in: "shop") }
        #expect(try await Live.eventually { server.logins.count > asked })
        letGo.set(true)
        #expect(try await second.value.rows == [["1"]])
        try await first.value

        // For no longer than the connect timeout, then it fails with the server’s sentence.
        let keep = LockedValue(true)
        let holder = Task { try await session.withConnection(to: "shop") { _ in while keep.value { try await Task.sleep(for: .milliseconds(20)) } } }
        #expect(try await Live.eventually { await pool.counts.lent == 1 })
        let started = ContinuousClock.now
        let waited = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "shop") }
        let elapsed = started.duration(to: .now)
        #expect(waited?.errorDescription?.contains(message) == true, "\(waited?.errorDescription ?? "")")
        #expect(waited?.isConnectionFailure == false)
        #expect(elapsed >= limit - .milliseconds(100) && elapsed < limit + .seconds(15), "\(elapsed)")
        keep.set(false)
        try await holder.value
        await session.disconnect()
    }

    // MARK: Names

    @Test("Under a binary collation two databases whose names differ only in how an accent is written get a pool each, and a pooled connection a USE took to one is taken back to the other before it’s lent again; under the usual collations names that differ only in case share a pool: catches a statement for one database run in its twin")
    func poolsByName() async throws {
        let names = ["caf\u{E9}", "cafe\u{301}"]
        let server = try await ScriptedTDSServer.start { settings in
            settings.collationName = "Latin1_General_100_BIN2"
            settings.respond = { request in
                if request.sql.hasPrefix("USE ") { return [.useDatabase(names[1])] }
                return [.rows([.init("db", "nvarchar(128)")], [[request.database]])]
            }
        }
        defer { server.stop() }
        let session = try await SQLServerConnector.scripted().connect(server.profile(database: "shop"), secrets: server.secrets) as! TDSClientSession
        /// The database a read on the session’s pool for `database` ran in.
        func ranIn(_ database: String) async throws -> String {
            let read = try await session.query("SELECT DB_NAME()", in: database)
            return (read.rows.first?.first ?? nil) ?? ""
        }
        for name in names {
            let database = try await ranIn(name)
            #expect(ScalarName.same(database, name), "\(Array(database.unicodeScalars))")
        }
        #expect(session.pools.count == 3 && names.allSatisfy { name in session.pools.contains { ScalarName.same($0.database, name) } })
        // A USE takes the first twin’s connection to the second; the pool takes it back before lending it again.
        try await session.withConnection(to: names[0]) { connection in _ = try await connection.execute("USE [\(names[1])]") }
        let back = try await ranIn(names[0])
        #expect(ScalarName.same(back, names[0]), "\(Array(back.unicodeScalars))")
        #expect(server.events.contains(.reset))
        await session.disconnect()

        // The usual collations take names that differ only in case for one database.
        let usual = try await ScriptedTDSServer.start { settings in
            settings.respond = { request in [.rows([.init("db", "nvarchar(128)")], [[request.database]])] }
        }
        defer { usual.stop() }
        let shared = try await SQLServerConnector.scripted().connect(usual.profile(database: "shop"), secrets: usual.secrets) as! TDSClientSession
        _ = try await shared.query("SELECT 1", in: "SHOP")
        #expect(shared.pools.map(\.database) == ["shop"])
        await shared.disconnect()
    }
}
