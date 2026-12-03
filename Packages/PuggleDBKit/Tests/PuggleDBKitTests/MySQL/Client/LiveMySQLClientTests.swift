import Foundation
import Testing
@testable import PuggleDBKit

/// The client against every live server the run started: Aurora-like ones (the master user on
/// `mysql_native_password` on 8.0, TLS required on 8.4) and fresh installs (every account on `caching_sha2_password`,
/// TLS offered but optional, local files off).
@Suite("Live: MySQL client", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLClientTests {
    @Test("admin signs in with the plug-in its account has, over TLS that verifies the identity, and the server’s facts read as it’s set up: catches a broken greeting, SSLRequest, TLS or scramble", arguments: MySQLLive.Server.allCases)
    func signsIn(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let facts = try await MySQLLive.facts(of: server)
        let session = try await MySQLLive.session(for: server)
        defer { Task { await session.disconnect() } }
        #expect(session.server.version == facts.version && session.server.version.major >= 8)
        #expect(session.server.flavor == .mysql && !session.server.isAurora)
        #expect(session.server.serverDescription == "MySQL \(facts.version)")
        // The greeting names the plug-in new accounts get: native on the Aurora-like 8.0, caching_sha2 everywhere else.
        #expect(session.server.defaultAuthPlugin == facts.defaultPlugin, "\(server)")
        #expect(session.server.characterSet == "utf8mb4")
        #expect(session.server.currentUser.hasPrefix(MySQLLive.user + "@"))
        if MySQLLive.caPEM != nil {
            #expect(session.server.tlsVersion != nil)
            #expect(session.server.tlsCipher != nil)
        }
        #expect(session.server.localInfile == facts.localInfile)
        #expect(session.server.requiresSecureTransport == facts.requiresSecureTransport)
        #expect(await session.aurora == nil)
    }

    @Test("A caching_sha2_password account signs in by full authentication and then fast authentication: catches a broken SHA-256 scramble or full-auth exchange", arguments: MySQLLive.Server.allCases)
    func signsInTwiceWithCachingSHA2(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let first = try await MySQLLive.session(for: server)
        let plugin = try await first.query("SELECT plugin FROM mysql.user WHERE CONCAT(user, '@', host) = CURRENT_USER()", in: "").rows.first?.first ?? nil
        let result = try await first.query("SELECT CURRENT_USER() AS me, @@version AS version", in: "")
        #expect(result.rows.first?.first??.hasPrefix(MySQLLive.user + "@") == true)
        await first.disconnect()
        guard plugin == "caching_sha2_password" else { return }
        // The server now has the account in its cache: the next sign-in is a fast one.
        let second = try await MySQLLive.session(for: server)
        let again = try await second.query("SELECT 2", in: "")
        #expect(again.rows == [["2"]])
        await second.disconnect()
    }

    @Test("A query returns its columns and rows as canonical text, NULL as nil, through the session’s pool: catches broken text rows or column definitions", arguments: MySQLLive.Server.allCases)
    func queryReturnsRows(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        defer { Task { await session.disconnect() } }
        let result = try await session.query("SELECT 1 AS one, 'héllo wörld 🐶' AS greeting, NULL AS nothing, CAST(12.50 AS DECIMAL(10,2)) AS price", in: "")
        #expect(result.columns.map(\.name) == ["one", "greeting", "nothing", "price"])
        #expect(result.rows == [["1", "héllo wörld 🐶", nil, "12.50"]])
        #expect(result.columns[0].type.category == .integer)
        #expect(result.columns[1].type.category == .text)
        #expect(result.columns[3].type.category == .decimal)
        #expect(result.rowsAffected == 1)
    }

    @Test("Statements without results report their counts, and errors come back as the server’s numbers: catches broken OK or ERR packets", arguments: MySQLLive.Server.allCases)
    func countsAndErrors(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("client_counts", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, name VARCHAR(20))", in: database)
            let insert = try await session.execute("INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c')", in: database)
            #expect(insert.last?.rowsAffected == 3)
            let update = try await session.execute("UPDATE t SET name = 'a' WHERE id <= 2", in: database)
            #expect(update.last?.rowsAffected == 2, "UPDATE reports the rows its WHERE matched (CLIENT_FOUND_ROWS)")
            do {
                _ = try await session.execute("SELECT * FROM missing_table", in: database)
                Issue.record("A missing table should fail")
            } catch let error as any RelationalServerError {
                #expect(error.serverMessage.number == 1146)
                #expect(error.serverMessage.code == "42S02")
            }
        }
    }
}
