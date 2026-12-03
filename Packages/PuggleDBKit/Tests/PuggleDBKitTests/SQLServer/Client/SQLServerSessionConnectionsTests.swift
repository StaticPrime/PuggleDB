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
}
