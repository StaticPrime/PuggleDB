import Foundation
import Testing
@testable import PuggleDBKit

/// The client against MySQL 8.0, set up like Aurora MySQL 3: the master user on `mysql_native_password`, TLS offered
/// but optional, local files on.
@Suite("Live: MySQL client 8.0", .enabled(if: MySQLLive.isAvailable), .timeLimit(.minutes(5)))
struct LiveMySQLClient80Tests {
    @Test("The master user signs in to 8.0 with mysql_native_password over TLS that verifies the identity: catches a broken greeting, SSLRequest, TLS or native scramble")
    func signsInWithNativePassword() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        #expect(session.server.version.major == 8)
        #expect(session.server.version.minor == 0)
        #expect(session.server.flavor == .mysql)
        #expect(session.server.defaultAuthPlugin == "mysql_native_password")
        #expect(session.server.characterSet == "utf8mb4")
        #expect(session.server.currentUser.hasPrefix(MySQLLive.user + "@"))
        if MySQLLive.caPEM != nil {
            #expect(session.server.tlsVersion != nil)
            #expect(session.server.tlsCipher != nil)
        }
        #expect(session.server.localInfile)
        #expect(!session.server.requiresSecureTransport)
        #expect(await session.aurora == nil)
    }

    @Test("A query returns its columns and rows as canonical text, NULL as nil, through the session’s pool: catches broken text rows or column definitions")
    func queryReturnsRows() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        let result = try await session.query("SELECT 1 AS one, 'héllo wörld 🐶' AS greeting, NULL AS nothing, CAST(12.50 AS DECIMAL(10,2)) AS price", in: "")
        #expect(result.columns.map(\.name) == ["one", "greeting", "nothing", "price"])
        #expect(result.rows == [["1", "héllo wörld 🐶", nil, "12.50"]])
        #expect(result.columns[0].type.category == .integer)
        #expect(result.columns[1].type.category == .text)
        #expect(result.columns[3].type.category == .decimal)
        #expect(result.rowsAffected == 1)
    }

    @Test("Statements without results report their counts, and errors come back as the server’s numbers: catches broken OK or ERR packets")
    func countsAndErrors() async throws {
        try await MySQLLive.withScratchDatabase("client_counts", on: .mysql80) { session, database in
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

/// The client against MySQL 8.4, set up like Aurora MySQL 8.4: TLS required, the master user on
/// `caching_sha2_password`, local files off.
@Suite("Live: MySQL client 8.4", .enabled(if: MySQLLive.is84Available), .timeLimit(.minutes(5)))
struct LiveMySQLClient84Tests {
    @Test("The master user signs in to 8.4 with caching_sha2_password over TLS, by full authentication and then fast authentication: catches a broken SHA-256 scramble or full-auth exchange")
    func signsInWithCachingSHA2() async throws {
        let first = try await MySQLLive.session(for: .mysql84)
        #expect(first.server.version.major == 8)
        #expect(first.server.version.minor == 4)
        #expect(first.server.defaultAuthPlugin == "caching_sha2_password")
        #expect(first.server.requiresSecureTransport)
        #expect(first.server.tlsVersion != nil)
        let result = try await first.query("SELECT CURRENT_USER() AS me, @@version AS version", in: "")
        #expect(result.rows.first?.first??.hasPrefix(MySQLLive.user + "@") == true)
        await first.disconnect()
        // The server now has the account in its cache: the next sign-in is a fast one.
        let second = try await MySQLLive.session(for: .mysql84)
        let again = try await second.query("SELECT 2", in: "")
        #expect(again.rows == [["2"]])
        await second.disconnect()
    }
}
