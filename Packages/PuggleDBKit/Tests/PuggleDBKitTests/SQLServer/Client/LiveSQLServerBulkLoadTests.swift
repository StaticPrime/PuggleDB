import Foundation
import Testing
@testable import PuggleDBKit

/// Bulk loads against a real server: batches, the load’s options, refused rows, and a load stopped part way.
@Suite("Live: SQL Server client bulk load", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct LiveSQLServerBulkLoadTests {
    private static let columns = [
        SQLServerBulkColumn(name: "id", typeName: "int", isNullable: false),
        SQLServerBulkColumn(name: "name", typeName: "nvarchar(40)"),
        SQLServerBulkColumn(name: "code", typeName: "varchar(10)"),
        SQLServerBulkColumn(name: "price", typeName: "decimal(10,2)"),
        SQLServerBulkColumn(name: "born", typeName: "datetime2(3)"),
        SQLServerBulkColumn(name: "photo", typeName: "varbinary(max)"),
        SQLServerBulkColumn(name: "note", typeName: "nvarchar(max)"),
    ]

    private static let table = "CREATE TABLE dbo.pets (id int NOT NULL PRIMARY KEY, name nvarchar(40), code varchar(10), price decimal(10,2), born datetime2(3), photo varbinary(max), note nvarchar(max))"

    private static func rows(_ range: ClosedRange<Int>) -> AsyncThrowingStream<[RelationalRow], any Error> {
        AsyncThrowingStream { continuation in
            var chunk: [RelationalRow] = []
            for id in range {
                chunk.append([String(id), "Pug \(id) 🐶", "C\(id % 1000)", "\(id).25", "2024-05-08 12:35:29.123", id % 2 == 0 ? "0x0102" : nil,
                              id == range.lowerBound ? String(repeating: "x", count: 20_000) : nil])
                if chunk.count == 300 {
                    continuation.yield(chunk)
                    chunk = []
                }
            }
            if !chunk.isEmpty { continuation.yield(chunk) }
            continuation.finish()
        }
    }

    @Test("Rows load in batches of the given size, every type arriving as sent: catches a batch whose rows the server never committed")
    func loadsInBatches() async throws {
        try await SQLServerLive.withScratchDatabase("bulkload", on: .sql2022) { session, database in
            _ = try await session.execute(Self.table, in: database)
            let connection = try await session.openConnection(database: database)
            let loaded = try await connection.bulkLoad(into: RelationalObjectRef(database: database, schema: "dbo", name: "pets"), columns: Self.columns,
                                                      rows: Self.rows(1...2_500), options: SQLServerBulkLoadOptions(tableLock: true, batchSize: 1_000))
            #expect(loaded == 2_500)
            let check = try await connection.query("SELECT COUNT(*), SUM(CAST(price AS decimal(20,2))), MAX(LEN(note)) FROM dbo.pets")
            #expect(check.rows == [["2500", "3126875.00", "20000"]])
            let first = try await connection.query("SELECT name, code, born, photo FROM dbo.pets WHERE id IN (1, 2) ORDER BY id")
            #expect(first.rows.map { $0[0] } == ["Pug 1 🐶", "Pug 2 🐶"])
            #expect(first.rows[1][1] == "C2" && first.rows[1][3] == "0x0102" && first.rows[0][3] == nil)
            #expect(first.rows[0][2]?.hasPrefix("2024-05-08 12:35:29.123") == true)
            #expect(try await connection.query("SELECT 1").rows == [["1"]])
            await connection.close()
        }
    }

    @Test("A batch the server refuses throws its error and keeps none of its rows, earlier batches stay, and the connection goes on: catches a refused load that leaves the connection out of step")
    func refusedBatch() async throws {
        try await SQLServerLive.withScratchDatabase("bulkrefused", on: .sql2022) { session, database in
            _ = try await session.execute(Self.table, in: database)
            let connection = try await session.openConnection(database: database)
            let duplicates = AsyncThrowingStream<[RelationalRow], any Error> { continuation in
                continuation.yield((1...10).map { [String($0), "a", nil, nil, nil, nil, nil] })
                continuation.yield([["5", "duplicate", nil, nil, nil, nil, nil]])
                continuation.finish()
            }
            await #expect(throws: (any Error).self) {
                _ = try await connection.bulkLoad(into: RelationalObjectRef(database: database, schema: "dbo", name: "pets"), columns: Self.columns,
                                                  rows: duplicates, options: SQLServerBulkLoadOptions(batchSize: 10))
            }
            #expect(try await connection.query("SELECT COUNT(*) FROM dbo.pets").rows == [["10"]])
            await connection.close()
        }
    }

    @Test("A load whose rows throw part way drops the open batch and rethrows: catches rows of a stopped load left in the table")
    func stoppedLoad() async throws {
        try await SQLServerLive.withScratchDatabase("bulkstopped", on: .sql2022) { session, database in
            _ = try await session.execute(Self.table, in: database)
            let connection = try await session.openConnection(database: database)
            struct Stop: Error {}
            let failing = AsyncThrowingStream<[RelationalRow], any Error> { continuation in
                continuation.yield((1...50).map { [String($0), "a", nil, nil, nil, nil, nil] })
                continuation.finish(throwing: Stop())
            }
            await #expect(throws: Stop.self) {
                _ = try await connection.bulkLoad(into: RelationalObjectRef(database: database, schema: "dbo", name: "pets"), columns: Self.columns,
                                                  rows: failing, options: SQLServerBulkLoadOptions(batchSize: nil))
            }
            #expect(try await connection.query("SELECT COUNT(*) FROM dbo.pets").rows == [["0"]])
            await connection.close()
        }
    }

    @Test("Identity values load as given with keepIdentity, and are numbered by the server without it: catches a keep-identity option the server ignores")
    func identity() async throws {
        try await SQLServerLive.withScratchDatabase("bulkidentity", on: .sql2022) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.t (id int IDENTITY(1,1) PRIMARY KEY, name nvarchar(10))", in: database)
            let connection = try await session.openConnection(database: database)
            let target = RelationalObjectRef(database: database, schema: "dbo", name: "t")
            let columns = [SQLServerBulkColumn(name: "id", typeName: "int", isNullable: false), SQLServerBulkColumn(name: "name", typeName: "nvarchar(10)")]
            let numbered = try await connection.bulkLoad(into: target, columns: columns, rows: AsyncThrowingStream { continuation in
                continuation.yield([["100", "a"], ["200", "b"]])
                continuation.finish()
            }, options: SQLServerBulkLoadOptions())
            let kept = try await connection.bulkLoad(into: target, columns: columns, rows: AsyncThrowingStream { continuation in
                continuation.yield([["500", "c"]])
                continuation.finish()
            }, options: SQLServerBulkLoadOptions(keepIdentity: true))
            #expect(numbered == 2 && kept == 1)
            #expect(try await connection.query("SELECT id, name FROM dbo.t ORDER BY id").rows == [["1", "a"], ["2", "b"], ["500", "c"]])
            await connection.close()
        }
    }

    @Test("xml, text, ntext and image columns load as TDS requires them sent: catches a column kind whose rows the server can’t read")
    func legacyAndXMLColumns() async throws {
        try await SQLServerLive.withScratchDatabase("bulkkinds", on: .sql2022) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.t (id int NOT NULL, doc xml, old text, older ntext, picture image, big varchar(max))", in: database)
            let connection = try await session.openConnection(database: database)
            let columns = [
                SQLServerBulkColumn(name: "id", typeName: "int", isNullable: false), SQLServerBulkColumn(name: "doc", typeName: "xml"),
                SQLServerBulkColumn(name: "old", typeName: "text"), SQLServerBulkColumn(name: "older", typeName: "ntext"),
                SQLServerBulkColumn(name: "picture", typeName: "image"), SQLServerBulkColumn(name: "big", typeName: "varchar(max)"),
            ]
            let loaded = try await connection.bulkLoad(into: RelationalObjectRef(database: database, schema: "dbo", name: "t"), columns: columns,
                                                      rows: AsyncThrowingStream { continuation in
                continuation.yield([["1", "<pug name=\"Otis\"/>", "plain", "ünïcode", "0x0A0B0C", String(repeating: "z", count: 9_000)],
                                    ["2", nil, nil, nil, nil, nil]])
                continuation.finish()
            }, options: SQLServerBulkLoadOptions(batchSize: nil))
            #expect(loaded == 2)
            let back = try await connection.query("SELECT CAST(doc AS nvarchar(max)), CAST(old AS varchar(10)), CAST(older AS nvarchar(10)), CAST(picture AS varbinary(10)), LEN(big) FROM dbo.t ORDER BY id")
            #expect(back.rows == [["<pug name=\"Otis\"/>", "plain", "ünïcode", "0x0A0B0C", "9000"], [nil, nil, nil, nil, nil]])
            await connection.close()
        }
    }

    @Test("json and vector columns load on SQL Server 2025, sent as text the server converts: catches a 2025 type the bulk load can’t send")
    func jsonAndVector() async throws {
        guard SQLServerLive.is2025Available else { return }
        try await SQLServerLive.withScratchDatabase("bulk2025", on: .sql2025) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.t (id int NOT NULL, doc json, embedding vector(3))", in: database)
            let connection = try await session.openConnection(database: database)
            let loaded = try await connection.bulkLoad(
                into: RelationalObjectRef(database: database, schema: "dbo", name: "t"),
                columns: [SQLServerBulkColumn(name: "id", typeName: "int", isNullable: false), SQLServerBulkColumn(name: "doc", typeName: "json"),
                          SQLServerBulkColumn(name: "embedding", typeName: "vector(3)")],
                rows: AsyncThrowingStream { continuation in
                    continuation.yield([["1", #"{"a":1}"#, "[1,2.5,-3]"], ["2", nil, nil]])
                    continuation.finish()
                }, options: SQLServerBulkLoadOptions(batchSize: nil))
            #expect(loaded == 2)
            let back = try await connection.query("SELECT doc, embedding FROM dbo.t ORDER BY id")
            #expect(back.rows.first?[0] == #"{"a":1}"# && back.rows.first?[1] == "[1,2.5,-3]" && back.rows.last == [nil, nil])
            await connection.close()
        }
    }
}
