import Foundation
import Testing
@testable import PuggleDBKit

/// The local Snowflake stand-in a run started (`PUGGLEDB_LIVE_SNOWFLAKE`, a base URL such as `http://127.0.0.1:16461`).
/// It takes any account, user and password, and keeps everything in memory until it stops. Live tests skip without it.
enum SnowflakeLive {
    static var baseURL: URL? {
        ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_SNOWFLAKE"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    static var isAvailable: Bool { baseURL != nil }

    static func profile(database: String = "") -> SnowflakeProfile {
        let url = baseURL ?? URL(string: "http://127.0.0.1:16461")!
        return SnowflakeProfile(name: "Stand-in", account: "puggle", host: url.host ?? "127.0.0.1", port: url.port ?? 80, usesTLS: url.scheme == "https",
                                user: "puggle", database: database)
    }

    static let secrets = ConnectionSecrets(password: "stand-in")

    static func events(_ connection: any RelationalConnection, _ sql: String, parameters: [RelationalParameter] = [],
                       options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> [RelationalEvent] {
        var events: [RelationalEvent] = []
        for try await event in connection.run(sql, parameters: parameters, options: options) {
            events.append(event)
        }
        return events
    }

    /// Whether SHOW DATABASES' result lists a database of this name. SHOW's LIKE matches more names than one, and the
    /// stand-in doesn't apply it at all (it lists every database), so the rows are matched by name.
    static func hasDatabase(_ name: String, in result: RelationalResult) -> Bool {
        guard let column = result.columns.firstIndex(where: { $0.name.lowercased() == "name" }) else { return false }
        return result.rows.contains { row in row.indices.contains(column) && row[column].map { SnowflakeNames.same($0, name) } == true }
    }

    static func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
        events.flatMap { event -> [RelationalRow] in
            if case .rows(let batch) = event { return batch.rows }
            return []
        }
    }

    static func errors(_ events: [RelationalEvent]) -> [RelationalMessage] {
        events.compactMap { event in
            if case .message(let message) = event, message.isError { return message }
            return nil
        }
    }
}

@Suite("Live: Snowflake client", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeClientTests {
    @Test("Test Connection reaches the stand-in, signs in, reads the version and lists the databases")
    func testConnection() async throws {
        let steps = LockedValue<[ConnectionTestStep]>([])
        let result = try await SnowflakeConnector().test(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets) { step in
            steps.withLock { $0.append(step) }
        }
        let finished = steps.value.filter { $0.outcome != .running }
        #expect(finished.map(\.kind) == [.tunneling, .connecting, .authenticating, .serverVersion, .listingDatabases])
        #expect(finished.dropFirst().allSatisfy { $0.outcome == .succeeded })
        #expect(result.serverDescription.hasPrefix("Snowflake"))
        #expect(result.tlsVersion == nil)
    }

    @Test("Statements run with bindings, their rows come back as canonical text, and the session's state is tracked")
    func statements() async throws {
        let session = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        let connection = try await session.openSnowflakeConnection(to: "")
        do {
            var events = try await SnowflakeLive.events(connection, "CREATE DATABASE LIVE_SF_CORE")
            #expect(SnowflakeLive.errors(events).isEmpty)
            events = try await SnowflakeLive.events(connection, "USE DATABASE LIVE_SF_CORE")
            #expect(events.contains(.databaseChanged("LIVE_SF_CORE")))
            #expect(connection.database == "LIVE_SF_CORE")
            #expect(await connection.context.schema == "PUBLIC")

            events = try await SnowflakeLive.events(connection, """
                CREATE TABLE ITEMS (ID NUMBER(38,0), NAME VARCHAR, PRICE NUMBER(10,2), RATIO FLOAT, OK BOOLEAN, MADE DATE, SEEN TIMESTAMP_NTZ, BYTES BINARY)
                """)
            #expect(SnowflakeLive.errors(events).isEmpty)

            let insert = "INSERT INTO ITEMS VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
            let types: [RelationalColumnType] = [
                RelationalColumnType(name: "NUMBER(38,0)", category: .integer), RelationalColumnType(name: "VARCHAR", category: .text),
                RelationalColumnType(name: "NUMBER(10,2)", category: .decimal), RelationalColumnType(name: "FLOAT", category: .floatingPoint),
                RelationalColumnType(name: "BOOLEAN", category: .boolean), RelationalColumnType(name: "DATE", category: .date),
                RelationalColumnType(name: "TIMESTAMP_NTZ", category: .timestamp), RelationalColumnType(name: "BINARY", category: .binary),
            ]
            let values: [String?] = ["1", "Tea’s “best”", "12.5", "0.25", "true", "2024-02-29", "2024-01-02 03:04:05.123456", "CAFE"]
            events = try await SnowflakeLive.events(connection, insert, parameters: zip(values, types).map { RelationalParameter(value: $0, type: $1) })
            #expect(SnowflakeLive.errors(events).isEmpty)
            #expect(events.contains { if case .rowsAffected(1, _) = $0 { true } else { false } })

            let many = try await connection.executeMany(insert, types: types, rows: [
                ["2", "Coffee", "3", "1e+100", "false", "1999-12-31", "1970-01-01 00:00:00", "00FF"],
                ["3", nil, nil, nil, nil, nil, nil, nil],
            ])
            #expect(many == 2)

            events = try await SnowflakeLive.events(connection, "SELECT * FROM ITEMS ORDER BY ID")
            #expect(SnowflakeLive.errors(events).isEmpty)
            guard case .columns(let columns) = events.first else {
                Issue.record("No columns: \(events)")
                return
            }
            #expect(columns.map(\.name) == ["ID", "NAME", "PRICE", "RATIO", "OK", "MADE", "SEEN", "BYTES"])
            #expect(columns.map(\.type.category) == [.integer, .text, .decimal, .floatingPoint, .boolean, .date, .timestamp, .binary])
            #expect(columns[2].type.name == "NUMBER(10,2)")
            let rows = SnowflakeLive.rows(events)
            #expect(rows.count == 3)
            if rows.count == 3 {
                #expect(rows[0] == ["1", "Tea’s “best”", "12.50", "0.25", "true", "2024-02-29", "2024-01-02 03:04:05.123456", "CAFE"])
                #expect(rows[1] == ["2", "Coffee", "3.00", "1e+100", "false", "1999-12-31", "1970-01-01 00:00:00", "00FF"])
                #expect(rows[2] == ["3", nil, nil, nil, nil, nil, nil, nil])
            }
            #expect(events.last == .resultEnded(rowCount: 3, summary: "3 rows"))

            // The first rows only, and values cut.
            events = try await SnowflakeLive.events(connection, "SELECT NAME FROM ITEMS ORDER BY ID",
                                                    options: RelationalExecuteOptions(maxRows: 1, maxValueLength: 3))
            #expect(SnowflakeLive.rows(events) == [["Tea"]])
            #expect(events.contains { if case .rows(let batch) = $0 { batch.truncatedCells == [RelationalCellIndex(row: 0, column: 0)] } else { false } })
            #expect(events.last == .resultEnded(rowCount: 3, summary: "3 rows"))

            // A transaction begins and ends.
            events = try await SnowflakeLive.events(connection, "BEGIN")
            #expect(events.contains(.transactionStatus(.inTransaction)))
            #expect(await connection.transactionStatus == .inTransaction)
            _ = try await connection.execute("DELETE FROM ITEMS")
            events = try await SnowflakeLive.events(connection, "ROLLBACK")
            #expect(events.contains(.transactionStatus(.idle)))
            #expect(try await connection.query("SELECT COUNT(*) AS N FROM ITEMS").rows == [["3"]])

            // A statement's error is a message, with Snowflake's code and the query's ID.
            events = try await SnowflakeLive.events(connection, "SELECT * FROM NO_SUCH_TABLE")
            let error = try #require(SnowflakeLive.errors(events).first)
            #expect(error.number != nil)
            #expect(!error.message.isEmpty)

            // The pool works in the database it's asked for.
            let pooled = try await session.query("SELECT COUNT(*) FROM ITEMS", in: "LIVE_SF_CORE")
            #expect(pooled.rows == [["3"]])
            #expect(try await session.databases().contains { $0.name == "LIVE_SF_CORE" })
        } catch {
            await connection.close()
            await session.disconnect()
            throw error
        }
        await connection.close()
        await session.disconnect()
    }
}
