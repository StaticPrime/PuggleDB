import Foundation
import Testing
@testable import PuggleDBKit

/// What a signed-in MariaDB connection does on the live servers: says which server it reached, so a statement can be
/// stopped; reads MariaDB’s extended column metadata; keeps read-only sessions read-only.
@Suite("Live: MariaDB sessions", .enabled(if: MariaDBClientLive.hasServers), .serialized, .timeLimit(.minutes(5)))
struct LiveMariaDBSessionTests {
    typealias Live = MariaDBClientLive

    @Test("A MariaDB connection says right after its sign-in which server it reached, for any account, and that the server knows it by its number, and Stop ends a running statement with the connection going on: catches a stop that can’t check its server")
    func stop() async throws {
        for server in Live.servers {
            let session = try await Live.session(server)
            let connection = try await session.openConnection(database: "")
            let client = try #require(connection as? MySQLClientConnection)
            let identity = try #require(client.server.value, "\(server)")
            #expect(identity.split(separator: " ").count >= 4 && client.keepsNumbers.value, "\(server): \(identity)")
            let started = ContinuousClock.now
            let running = Task { try await connection.execute("SELECT SLEEP(30)") }
            try await Task.sleep(for: .milliseconds(500))
            await connection.cancel()
            await #expect(throws: CancellationError.self) { _ = try await running.value }
            #expect(started.duration(to: .now) < .seconds(15), "\(server)")
            #expect(try await connection.query("SELECT 'still here'").rows == [["still here"]], "\(server)")
            let again = try await session.openConnection(database: "")
            #expect((again as? MySQLClientConnection)?.server.value == identity, "\(server): the same server says the same")
            await again.close()
            await connection.close()
            await session.disconnect()
            let limited = try await Live.session(server, user: Live.limitedUser)
            let own = try await limited.openConnection(database: "")
            #expect((own as? MySQLClientConnection)?.server.value == identity, "\(server): an account without privileges reads it too")
            await own.close()
            await limited.disconnect()
        }
    }

    @Test("A read-only MariaDB session’s transactions are read-only on 10.11, which has no transaction_read_only, and on 12.3: catches a read-only session that can write")
    func readOnly() async throws {
        for server in Live.servers {
            let session = try await Live.connector.connect(Live.profile(server, isReadOnly: true), secrets: Live.secrets)
            let variable = session.server.version >= MySQLVersion(major: 11, minor: 1) ? "@@transaction_read_only" : "@@tx_read_only"
            #expect(try await session.query("SELECT \(variable)", in: "").rows == [["1"]], "\(server)")
            await session.disconnect()
        }
    }

    @Test("A MariaDB connection given a time limit sets max_statement_time, in seconds, with the other session settings: catches MySQL’s max_execution_time, which MariaDB doesn’t have, sent with them")
    func timeLimit() async throws {
        for server in Live.servers {
            let session = try await Live.session(server)
            let connection = try #require(try await session.openConnection(database: "") as? MySQLClientConnection)
            try await connection.apply(MySQLSessionOptions(sqlSafeUpdates: true, maxExecutionTimeMs: 1_500))
            #expect(try await connection.query("SELECT @@max_statement_time = 1.5, @@sql_safe_updates").rows == [["1", "1"]], "\(server)")
            try await connection.apply(MySQLSessionOptions(maxExecutionTimeMs: 0))
            #expect(try await connection.query("SELECT @@max_statement_time = 0").rows == [["1"]], "\(server)")
            await connection.close()
            await session.disconnect()
        }
    }

    /// The column definitions `sql` answers with, read off the wire as the connection’s capabilities lay them out, in an
    /// operation of its own (a reply outside one is dropped); the connection is closed after, and at once should the
    /// server not answer within 30 seconds.
    static func definitions(_ sql: String, server: Live.Server, database: String = "") async throws -> [MySQLColumnDefinition] {
        let session = try await Live.session(server)
        defer { Task { await session.disconnect() } }
        let client = try #require(try await session.openConnection(database: database) as? MySQLClientConnection)
        #expect(client.capabilities.contains(.mariaDBExtendedMetadata), "\(server)")
        let operation = try client.beginOperation()
        let payloads = try await MySQLDeadline.run(.seconds(30), expire: { client.closeNow() }, onTimeout: { limit in
            MySQLProtocolError("no reply within \(limit)")
        }) {
            try await client.send([MySQLCommand.query.rawValue] + Array(sql.utf8), sequenceID: 0)
            var payloads: [[UInt8]] = []
            while true {
                let packet = try await client.nextPacket()
                payloads.append(packet.payload)
                if packet.isError || (payloads.count > 1 && packet.header == 0xFE && packet.payload.count < 0xFF_FFFF) { break }
            }
            return payloads
        }
        await client.endOperation(operation)
        await client.close()
        if payloads.last?.first == 0xFF { throw try MySQLErrorPacket(payloads.last ?? []).serverError }
        var reader = MySQLReader(payloads[0])
        let count = Int(try reader.readLength())
        return try payloads[1...count].map { try MySQLColumnDefinition(packet: $0, extendedMetadata: true) }
    }

    @Test("MariaDB connections ask for extended metadata and read each column’s type name (uuid, inet6, inet4) and JSON’s format, in plain and prepared statements alike: catches the metadata asked for and misread")
    func extendedMetadata() async throws {
        for server in Live.servers {
            try await Live.withScratchDatabase("meta", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE t (id UUID PRIMARY KEY, a6 INET6, a4 INET4, doc JSON, n INT)", in: database)
                _ = try await session.execute("""
                    INSERT INTO t VALUES ('123e4567-e89b-12d3-a456-426614174000', '::1', '10.0.0.1', '{"a": 1}', 7)
                    """, in: database)
                let columns = try await Self.definitions("SELECT id, a6, a4, doc, n FROM t", server: server, database: database)
                #expect(columns.map(\.mariaDBTypeName) == ["uuid", "inet6", "inet4", nil, nil], "\(server)")
                #expect(columns.map(\.mariaDBFormat) == [nil, nil, nil, "json", nil], "\(server)")
                #expect(columns.map(\.name) == ["id", "a6", "a4", "doc", "n"], "\(server)")
                let plain = try await session.query("SELECT id, a6, a4, doc, n FROM t", in: database)
                #expect(plain.rows.count == 1 && plain.rows.first?.count == 5 && plain.rows.first?.last == "7", "\(server)")
                #expect(plain.rows.first?[3] == #"{"a": 1}"#, "\(server)")
                let prepared = try await session.query("SELECT id, a6, a4, doc, n FROM t WHERE n = ?", parameters: [RelationalParameter(value: "7")],
                                                       in: database)
                #expect(prepared.rows == plain.rows, "\(server)")
            }
        }
    }
}
