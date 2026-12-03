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

    @Test("A session whose password comes from AWS Secrets Manager goes on reading it there: catches a password typed for an account taking the secret’s place")
    func newPasswordOfASecret() async throws {
        let signIn = MySQLSignIn(method: .secret(id: "shop", region: "us-east-1", credentials: AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "example")),
                                 readSecret: { _, _, _ in RDSSecret(username: "jane", password: "Pug-Secret-Pass-1") })
        signIn.usePassword("Pug-New-Pass-2")
        #expect(try await signIn.credentials().password == "Pug-Secret-Pass-1")
    }
}
