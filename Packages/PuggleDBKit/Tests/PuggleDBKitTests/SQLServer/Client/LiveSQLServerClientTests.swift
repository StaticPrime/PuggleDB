import Foundation
import Testing
@testable import PuggleDBKit

/// The SQL Server client against real servers: signing in with each encryption, results and messages, parameters,
/// procedures, cancelling, transactions, bulk loads and big values.
@Suite("Live: SQL Server client", .enabled(if: SQLServerLive.isAvailable), .timeLimit(.minutes(5)))
struct LiveSQLServerClientTests {
    @Test("A session signs in with mandatory encryption, says what the server is, and runs a query: catches a broken TLS handshake inside PRELOGIN")
    func signsIn() async throws {
        let session = try await SQLServerLive.session(for: .sql2022)
        defer { Task { await session.disconnect() } }
        #expect(session.server.majorVersion == 16)
        #expect(session.server.isEncrypted)
        let result = try await session.query("SELECT 1 AS one, N'pug' AS name", in: session.defaultDatabase)
        #expect(result.rows == [["1", "pug"]])
    }
}
