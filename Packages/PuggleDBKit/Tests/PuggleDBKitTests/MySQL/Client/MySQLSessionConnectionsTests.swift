import Foundation
import Testing
import os
@testable import PuggleDBKit

/// Whether a session’s connections are open, and one more that can’t be: against the scripted server, no Docker.
@Suite("MySQL session connections", .timeLimit(.minutes(1)))
struct MySQLSessionConnectionsTests {
    /// A server whose new connections can be ended as they’re set up, as a full server refuses them.
    private static func server(refusing: OSAllocatedUnfairLock<Bool>) async throws -> ScriptedMySQLServer {
        try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                if request.sql.contains("@puggledb_t_setup"), refusing.withLock({ $0 }) { return .dropConnection }
                return .text(["v"], [["1"]])
            }
        }
    }

    @Test("A session has an open connection while a pooled one or one of its own is, and none once the server ends them all: catches a server that’s gone taken for a full one, or the other way round")
    func openConnections() async throws {
        let server = try await Self.server(refusing: OSAllocatedUnfairLock(initialState: false))
        defer { server.stop() }
        let session = try await server.session()
        #expect(await !session.openConnectionIDs.isEmpty)
        let own = try await session.openConnection(to: "")
        server.dropConnections()
        #expect(await MySQLClientTestSupport.eventually { await session.openConnectionIDs.isEmpty })
        let again = try await session.openConnection(to: "")
        #expect(await !session.openConnectionIDs.isEmpty)
        await again.close()
        #expect(await session.openConnectionIDs.isEmpty)
        await own.close()
        await session.disconnect()
    }

    @Test("One more connection that can’t be opened, pooled or of its own, isn’t a lost connection while others are open, and is one when none is: catches a full server closing every console and transaction")
    func refusedConnection() async throws {
        let refusing = OSAllocatedUnfairLock(initialState: false)
        let server = try await Self.server(refusing: refusing)
        defer { server.stop() }
        let session = try await server.session { $0.initStatements = "SET @puggledb_t_setup = 1" }
        let own = try await session.openConnection(to: "")
        refusing.withLock { $0 = true }
        // A pool of its own for another database, so a connection must be opened.
        let refusedPooled = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "pugshop") }
        let refusedOwn = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(to: "pugshop") }
        for refused in [refusedPooled, refusedOwn] {
            #expect(refused?.isConnectionFailure == false)
            #expect(refused?.errorDescription?.isEmpty == false)
        }
        #expect(try await own.query("SELECT 1").rows == [["1"]])
        server.dropConnections()
        #expect(await MySQLClientTestSupport.eventually { await session.openConnectionIDs.isEmpty })
        let lostPooled = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "pugshop") }
        let lostOwn = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(to: "pugshop") }
        for lost in [lostPooled, lostOwn] { #expect(lost?.isConnectionFailure == true) }
        await session.disconnect()
    }

    @Test("A session told its account’s new password signs its later connections in with it, pooled or of their own, while what’s open goes on: catches a console refused as a wrong password right after the person changed it")
    func newPassword() async throws {
        let server = try await Self.server(refusing: OSAllocatedUnfairLock(initialState: false))
        defer { server.stop() }
        let session = try await server.session()
        let open = try await session.openConnection(to: "")
        server.changePassword(of: "admin", to: "Pug-New-Pass-2")
        let refused = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(to: "") }
        #expect(refused?.errorDescription?.contains("the password is wrong") == true)
        session.usePassword("Pug-New-Pass-2")
        let next = try await session.openConnection(to: "")
        #expect(try await next.query("SELECT 1").rows == [["1"]])
        // A pool of its own for another database, so a connection must be opened.
        #expect(try await session.query("SELECT 1", in: "pugshop").rows == [["1"]])
        #expect(try await open.query("SELECT 1").rows == [["1"]])
        await session.disconnect()
    }

    @Test("Two databases whose names differ only in how an accent is written each get connections of their own, and a pooled connection a statement moved to the other goes back before it’s lent again: catches a statement for one run in the other, as connections kept under a String take the two for one")
    func accentTwins() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let server = try await ScriptedMySQLServer.start { settings in
            settings.databases = ["pugshop", composed, decomposed]
            settings.respond = { _ in .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await server.session() as! MySQLClientSession
        for (marker, database) in [composed, decomposed, composed].enumerated() {
            _ = try await session.query("SELECT \(marker) AS puggledb_t_marker", in: database)
        }
        _ = try await session.execute("USE `\(decomposed)`", in: composed)
        _ = try await session.query("SELECT 3 AS puggledb_t_marker", in: composed)
        let ran = server.scriptedRequests.filter { $0.sql.contains("puggledb_t_marker") }
        #expect(ran.map { Array($0.database.unicodeScalars) } == [composed, decomposed, composed, composed].map { Array($0.unicodeScalars) },
                "\(ran.map { $0.database.unicodeScalars.map { String($0.value, radix: 16) } })")
        let pools = session.pools
        #expect(pools[ScalarName(composed)] != nil && pools[ScalarName(decomposed)] != nil && pools[ScalarName(composed)] !== pools[ScalarName(decomposed)])
        await session.disconnect()
    }

    @Test("A pooled connection the server has no room for waits, within the connect timeout, for one another caller has to come back, and fails at once when only the caller’s own could: catches the explorer’s second read refused while the first is out, and a caller waiting for itself")
    func waitsForRoom() async throws {
        let full = OSAllocatedUnfairLock(initialState: false)
        let server = try await ScriptedMySQLServer.start { settings in
            settings.signInRefusal = {
                full.withLock { $0 } ? ScriptedMySQLError(code: 1203, sqlState: "42000", message: "User admin already has more than 'max_user_connections' active connections") : nil
            }
            settings.respond = { _ in .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        // The connect timeout bounds the wait, and also every connect and refusal before it, which a busy Mac may take
        // seconds over: long enough for those, so only the wait is measured against it.
        let limit = Duration.seconds(10)
        let session = try await server.session { $0.connectTimeoutSeconds = 10 } as! MySQLClientSession
        full.withLock { $0 = true }
        let refusals: @Sendable () -> Int = { server.events.filter { $0 == .refused(code: 1203) }.count }
        let pool = try #require(session.pools[ScalarName("")])

        // Inside its own use of the pool’s only connection, a caller can’t wait for that one to come back.
        let nested = try await session.withConnection(to: "") { _ in
            let started = ContinuousClock.now
            let error = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "") }
            return (error?.errorDescription ?? "", started.duration(to: .now))
        }
        #expect(nested.0.contains("has too many connections open"), "\(nested.0)")
        #expect(nested.1 < limit / 2, "\(nested.1)")

        // Another caller’s read waits for it.
        let letGo = LockedValue(false)
        let first = Task { try await session.withConnection(to: "") { _ in while !letGo.value { try await Task.sleep(for: .milliseconds(20)) } } }
        #expect(await MySQLClientTestSupport.eventually { await pool.counts.lent == 1 })
        let asked = refusals()
        let second = Task { try await session.query("SELECT 1", in: "") }
        #expect(await MySQLClientTestSupport.eventually { refusals() > asked })
        letGo.set(true)
        #expect(try await second.value.rows == [["1"]])
        try await first.value

        // For no longer than the connect timeout, then it fails with the server’s sentence.
        let keep = LockedValue(true)
        let holder = Task { try await session.withConnection(to: "") { _ in while keep.value { try await Task.sleep(for: .milliseconds(20)) } } }
        #expect(await MySQLClientTestSupport.eventually { await pool.counts.lent == 1 })
        let started = ContinuousClock.now
        let waited = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "") }
        let elapsed = started.duration(to: .now)
        #expect(waited?.errorDescription?.contains("has too many connections open") == true, "\(waited?.errorDescription ?? "")")
        #expect(waited?.isConnectionFailure == false)
        #expect(elapsed >= limit - .milliseconds(100) && elapsed < limit + .seconds(15), "\(elapsed)")
        keep.set(false)
        try await holder.value
        await session.disconnect()
    }

    @Test("A caller that holds every connection of a full pool gets one more rather than wait for its own: catches a use inside another’s hanging for good")
    func fullPoolOfOwnConnections() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.poolSize = 1
        let session = try await server.session(connector: connector)
        let done = LockedValue(false)
        let nested = Task {
            defer { done.set(true) }
            return try await session.withConnection(to: "") { _ in try await session.query("SELECT 1", in: "").rows }
        }
        // A hang never finishes; a busy Mac only takes longer to open the one more.
        let finished = await MySQLClientTestSupport.eventually(within: .seconds(20)) { done.value }
        #expect(finished)
        if !finished { nested.cancel() }
        #expect(try await nested.value == [["1"]])
        await session.disconnect()
    }

    @Test("A session whose password comes from AWS Secrets Manager goes on reading it there: catches a password typed for an account taking the secret’s place")
    func newPasswordOfASecret() async throws {
        let signIn = MySQLSignIn(method: .secret(id: "shop", region: "us-east-1", credentials: AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "example")),
                                 readSecret: { _, _, _ in RDSSecret(username: "jane", password: "Pug-Secret-Pass-1") })
        signIn.usePassword("Pug-New-Pass-2")
        #expect(try await signIn.credentials().password == "Pug-Secret-Pass-1")
    }
}
