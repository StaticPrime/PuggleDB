import Foundation
import Testing
@testable import PuggleDBKit

@Suite("SQLite transfers")
struct SQLiteTransferTests {
    private func withDatabase(_ body: (any SQLiteSession, SQLiteTestFolder) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("transfers.sqlite"))
        let session = try await SQLiteConnector().open(profile)
        do {
            _ = try await session.execute("CREATE TABLE things (id INTEGER PRIMARY KEY, amount REAL, data BLOB, done BOOLEAN, note TEXT NOT NULL, extra)",
                                          in: "main")
            try await body(session, folder)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    private let things = RelationalObjectRef(database: "main", schema: "", name: "things")

    private var columns: [RelationalColumnInfo] {
        [("id", "INTEGER"), ("amount", "REAL"), ("data", "BLOB"), ("done", "BOOLEAN"), ("note", "TEXT"), ("extra", "")].enumerated().map {
            RelationalColumnInfo(name: $0.element.0, position: $0.offset + 1, type: SQLiteColumnTypes.type(declared: $0.element.1, isStrict: false))
        }
    }

    private func stream(_ batches: [[RelationalRow]]) -> AsyncThrowingStream<[RelationalRow], any Error> {
        AsyncThrowingStream { continuation in
            for batch in batches { continuation.yield(batch) }
            continuation.finish()
        }
    }

    @Test("A load binds each value by its column's type, in batches, and counts its rows")
    func load() async throws {
        try await withDatabase { session, _ in
            #expect(SQLiteDialect().capabilities.contains(.bulkLoad))
            #expect(RelationalTransferKind.bulkLoader(for: session) != nil)
            let loaded = try await session.withConnection(to: "main") { connection in
                try await SQLiteDialect().load(stream([
                    [["1", "1.5", "0x00FF", "true", "first", "0x01"], ["2", "2", nil, "false", "second", "text"]],
                    [["3", "abc", "plain", "1", "third", nil]],
                ]), into: things, columns: columns, on: connection)
            }
            #expect(loaded == 3)
            let rows = try await session.query("SELECT id, typeof(amount), typeof(data), done, typeof(done), typeof(extra) FROM things ORDER BY id",
                                               in: "main").rows
            // A column without a type takes text as text, even text that looks like a blob.
            #expect(rows == [["1", "real", "blob", "1", "integer", "text"], ["2", "real", "null", "0", "integer", "text"],
                             ["3", "text", "text", "1", "integer", "null"]])
            #expect(SQLiteBulkLoader.insertStatement(into: things, columns: Array(columns.prefix(2)))
                    == "INSERT INTO main.things (id, amount) VALUES (?1, ?2)")
        }
    }

    @Test("A load that fails leaves none of its rows, and the transaction it ran in goes on")
    func failure() async throws {
        try await withDatabase { session, _ in
            try await session.withConnection(to: "main") { connection in
                _ = try await connection.execute("BEGIN")
                _ = try await SQLiteDialect().load(stream([[["1", nil, nil, nil, "kept", nil]]]), into: things, columns: columns, on: connection)
                await #expect(throws: (any Error).self) {
                    try await SQLiteDialect().load(stream([[["2", nil, nil, nil, "gone", nil], ["3", nil, nil, nil, nil, nil]]]), into: things,
                                                   columns: columns, on: connection)
                }
                #expect(await connection.transactionStatus == .inTransaction)
                _ = try await connection.execute("COMMIT")
            }
            #expect(try await session.query("SELECT group_concat(note) FROM things", in: "main").rows == [["kept"]])

            // Without a transaction, the load is one of its own.
            await #expect(throws: (any Error).self) {
                try await session.withConnection(to: "main") { connection in
                    try await SQLiteDialect().load(stream([[["4", nil, nil, nil, "gone", nil]], [["4", nil, nil, nil, "twice", nil]]]), into: things,
                                                   columns: columns, on: connection)
                }
            }
            #expect(try await session.query("SELECT count(*) FROM things", in: "main").rows == [["1"]])
        }
    }

    @Test("An import into a new table widens both guessed columns one batch needs wider by making the table again inside its transaction, and every value goes in as it was: catches a column that never widened, so 007 went in as 7, or a second widening that undoes the first")
    func importWidensTwoColumns() async throws {
        try await withDatabase { session, folder in
            var csv = "n,code,label\n"
            for number in 1...10_001 { csv += "\(number),\(number),x\n" }
            csv += "3.25,007,y\n"
            let file = folder.file("widened.csv")
            try Data(csv.utf8).write(to: file)
            let job = RelationalImportJob(file: file, format: .csv(delimiter: "", hasHeader: true, nullText: ""),
                                          target: RelationalObjectRef(database: "main", schema: "", name: "widened"), createsTable: true)
            let report = try await job.run(session: session)
            #expect(report.documents == 10_002 && report.failed == 0 && report.issues.isEmpty)
            let types = try await session.query("SELECT name, type FROM pragma_table_info('widened') ORDER BY cid", in: "main").rows
            #expect(types == [["n", "DECIMAL(7,2)"], ["code", "TEXT"], ["label", "TEXT"]])
            let last = try await session.query("SELECT n, typeof(n), code, typeof(code) FROM widened WHERE label = 'y'", in: "main").rows
            #expect(last == [["3.25", "real", "007", "text"]])
            let kept = try await session.query("SELECT count(*) FROM widened WHERE label = 'x' AND typeof(n) = 'integer' AND typeof(code) = 'text' "
                                               + "AND code = CAST(n AS TEXT)", in: "main").rows
            #expect(kept == [["10001"]])
            let tables = try await session.query("SELECT name FROM sqlite_schema WHERE type = 'table' AND (name LIKE 'puggledb%' OR name LIKE 'widened%') "
                                                 + "ORDER BY name", in: "main").rows
            #expect(tables == [["widened"]])
        }
    }

    @Test("Types for an import's guesses, the identity of a file's table, and a busy file as a lock wait")
    func dialect() async throws {
        try await withDatabase { session, folder in
            let dialect = SQLiteDialect()
            #expect(dialect.transferTypeName(for: .bigInteger) == "INTEGER")
            #expect(dialect.transferTypeName(for: .decimal(precision: 10, scale: 2)) == "DECIMAL(10,2)")
            #expect(dialect.transferTypeName(for: .text(length: 10)) == "TEXT")
            #expect(dialect.transferIdentityInsert(for: things).enable.isEmpty)
            let sql = try #require(dialect.transferIdentitySQL(for: RelationalObjectRef(database: "main", schema: "", name: "THINGS")))
            let row = try #require(try await session.query(sql, in: "main").rows.first)
            #expect(row.count == 2 && row[1] == "things")
            #expect(row[0].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == folder.file("transfers.sqlite").resolvingSymlinksInPath().path)
            let missing = try #require(dialect.transferIdentitySQL(for: RelationalObjectRef(database: "main", schema: "", name: "nothing")))
            #expect(try await session.query(missing, in: "main").rows.first?[1] == nil)
            #expect(dialect.transferIsLockWait(SQLiteError(.busy, code: 5, message: "database is locked")))
            #expect(dialect.transferIsLockWait(SQLiteError(.busy, code: 517, message: "database is locked")))
            #expect(!dialect.transferIsLockWait(SQLiteError(.constraint, code: 1299, message: "NOT NULL constraint failed: things.note")))
        }
    }
}
