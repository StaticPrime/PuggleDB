import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's runs on real database files: values of every storage class, big results in batches, transactions, two
/// connections and a lock, stopping a statement, time limits, many rows at once and attached databases.
@Suite("SQLite runs")
struct SQLiteRunTests {
    private func withDatabase(busyTimeout: Int = SQLiteProfile.defaultBusyTimeoutMilliseconds,
                              _ body: (any SQLiteSession, SQLiteTestFolder) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        var profile = try await SQLiteConnector().createDatabase(at: folder.file("runs.sqlite"))
        profile.busyTimeoutMilliseconds = busyTimeout
        let session = try await SQLiteConnector().open(profile)
        do {
            try await body(session, folder)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    private func events(_ stream: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> [RelationalEvent] {
        var events: [RelationalEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    @Test("Every storage class reads as the shared model writes it, big blobs whole or cut, and binds back")
    func values() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let big = (0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
            let hex = SQLiteValueModel.hex(big.withUnsafeBytes { $0 })
            _ = try await connection.execute("CREATE TABLE v (i INTEGER, r REAL, t TEXT, b BLOB, n)")
            _ = try await connection.execute("INSERT INTO v VALUES (?, ?, ?, ?, ?)", parameters: [
                RelationalParameter(value: "-9223372036854775808", type: RelationalColumnType(name: "INTEGER", category: .integer)),
                RelationalParameter(value: "0.1", type: RelationalColumnType(name: "REAL", category: .floatingPoint)),
                RelationalParameter(value: "naïve 🐶\nline"),
                RelationalParameter(value: hex, type: RelationalColumnType(name: "BLOB", category: .binary)),
                RelationalParameter(value: nil),
            ])
            _ = try await connection.execute("INSERT INTO v VALUES (9223372036854775807, 1e308 * 10, '', x'', NULL)")
            let rows = try #require(try await connection.execute("SELECT i, r, t, b, n FROM v ORDER BY rowid").last?.rows)
            #expect(rows[0] == ["-9223372036854775808", "0.1", "naïve 🐶\nline", hex, nil])
            #expect(rows[1] == ["9223372036854775807", "inf", "", "0x", nil])
            let cut = try #require(try await connection.execute("SELECT t, b FROM v ORDER BY rowid LIMIT 1", parameters: [],
                                                                  options: RelationalExecuteOptions(maxValueLength: 5)).last)
            #expect(cut.rows == [["naïve", "0x" + String(hex.dropFirst(2).prefix(10))]])
            #expect(cut.truncatedCells == [RelationalCellIndex(row: 0, column: 0), RelationalCellIndex(row: 0, column: 1)])
            await connection.close()
        }
    }

    @Test("A big result comes in batches, rows past the limit are counted but not kept, and a batch's statements report in order")
    func batches() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let sql = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 1234) SELECT x FROM n; SELECT 'done'"
            let events = try await events(connection.run(sql, parameters: [], options: RelationalExecuteOptions()))
            let batches = events.compactMap { if case .rows(let batch) = $0 { batch.rows.count } else { nil } }
            #expect(batches == [500, 500, 234, 1])
            let ends = events.compactMap { if case .resultEnded(let count, let summary) = $0 { "\(count) \(summary)" } else { nil } }
            #expect(ends == ["1234 1234 rows", "1 1 row"])
            let limited = try await connection.execute(sql, parameters: [], options: RelationalExecuteOptions(maxRows: 10))
            #expect(limited.first?.rows.count == 10 && limited.first?.isCut == true && limited.last?.rows == [["done"]])
            await connection.close()
        }
    }

    @Test("BEGIN and COMMIT are reported as the transaction changes, and a pooled connection left in one is closed")
    func transactions() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let events = try await events(connection.run("BEGIN; CREATE TABLE t (a); INSERT INTO t VALUES (1); COMMIT", parameters: [],
                                                         options: RelationalExecuteOptions()))
            let statuses = events.compactMap { if case .transactionStatus(let status) = $0 { status } else { nil } }
            #expect(statuses == [.inTransaction, .idle])
            _ = try await connection.execute("BEGIN")
            #expect(await connection.isAutocommit == false)
            #expect(await connection.transactionStatus == .inTransaction)
            _ = try await connection.execute("ROLLBACK")
            try await session.withConnection(to: "main") { pooled in
                _ = try await pooled.execute("BEGIN; INSERT INTO t VALUES (2)")
            }
            // The pool rolled back what was left open.
            #expect(try await session.query("SELECT count(*) FROM t", in: "main").rows == [["1"]])
            await connection.close()
        }
    }

    @Test("A writer waits for another connection's lock up to the busy timeout, then fails in a sentence")
    func busy() async throws {
        try await withDatabase(busyTimeout: 300) { session, _ in
            let holder = try await session.openSQLiteConnection(to: "main")
            let waiter = try await session.openSQLiteConnection(to: "main")
            _ = try await holder.execute("CREATE TABLE t (a); BEGIN IMMEDIATE; INSERT INTO t VALUES (1)")
            let clock = ContinuousClock()
            let started = clock.now
            let refusal = await #expect(throws: RelationalStatementError.self) {
                _ = try await waiter.execute("INSERT INTO t VALUES (2)")
            }
            #expect(clock.now - started >= .milliseconds(250))
            #expect(refusal?.serverMessage.code == "SQLITE_BUSY")
            #expect(refusal?.serverMessage.message == "“runs.sqlite” is busy: another app, or another of PuggleDB’s connections, is writing to it. Try again once it’s done.")
            _ = try await holder.execute("COMMIT")
            _ = try await waiter.execute("INSERT INTO t VALUES (2)")
            await holder.close()
            await waiter.close()
        }
    }

    @Test("Stop interrupts a long statement, and one waiting for a lock, which end as cancelled; the connection goes on")
    func interrupt() async throws {
        try await withDatabase(busyTimeout: 30_000) { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let endless = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT count(*) FROM n"
            let running = Task { try await connection.execute(endless) }
            try await Task.sleep(for: .milliseconds(200))
            await connection.cancel()
            await #expect(throws: CancellationError.self) { _ = try await running.value }
            #expect(try await connection.execute("SELECT 42").last?.rows == [["42"]])

            let holder = try await session.openSQLiteConnection(to: "main")
            _ = try await holder.execute("CREATE TABLE t (a); BEGIN IMMEDIATE; INSERT INTO t VALUES (1)")
            let clock = ContinuousClock()
            let started = clock.now
            let waiting = Task { try await connection.execute("INSERT INTO t VALUES (2)") }
            try await Task.sleep(for: .milliseconds(200))
            waiting.cancel()
            await #expect(throws: CancellationError.self) { _ = try await waiting.value }
            #expect(clock.now - started < .seconds(5))
            await holder.close()
            await connection.close()
        }
    }

    @Test("A statement past its time limit is stopped and fails as a timeout")
    func timeout() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let endless = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT count(*) FROM n"
            let error = await #expect(throws: SQLiteError.self) {
                _ = try await connection.execute(endless, parameters: [], options: RelationalExecuteOptions(timeout: .milliseconds(300)))
            }
            #expect(error?.isTimeout == true)
            #expect(error?.serverMessage.message == "The statement ran past its time limit of 0.3 seconds and was stopped.")
            await connection.close()
        }
    }

    @Test("Many rows go in through one prepared statement, and a failing row is named")
    func executeMany() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            _ = try await connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            let rows = (1...1000).map { [RelationalParameter(value: "\($0)"), RelationalParameter(value: "name \($0)")] }
            #expect(try await connection.executeMany("INSERT INTO t VALUES (?, ?)", parameterRows: rows) == 1000)
            let failing = await #expect(throws: SQLiteError.self) {
                _ = try await connection.executeMany("INSERT INTO t VALUES (?, ?)", parameterRows: [
                    [RelationalParameter(value: "1001"), RelationalParameter(value: "ok")],
                    [RelationalParameter(value: "1002"), RelationalParameter(value: nil)],
                ])
            }
            #expect(failing?.reason == .constraint)
            #expect(failing?.serverMessage.message == "t.name can’t be NULL.")
            #expect(failing?.serverMessage.detail?.hasPrefix("Row 2 of 2.") == true)
            await connection.close()
        }
    }

    @Test("An attached database is on every connection, listed, and goes when it's detached")
    func attachments() async throws {
        try await withDatabase { session, folder in
            let other = try await SQLiteConnector().createDatabase(at: folder.file("archive.sqlite"))
            let console = try await session.openSQLiteConnection(to: "main")
            try await session.attach(SQLiteAttachment(schemaName: "archive", fileBookmark: other.fileBookmark, path: other.path))
            #expect(try await session.databases().map(\.name) == ["main", "temp", "archive"])
            _ = try await console.execute("CREATE TABLE archive.old (a); INSERT INTO archive.old VALUES (1)")
            #expect(try await session.query("SELECT a FROM archive.old", in: "archive").rows == [["1"]])
            #expect(await session.attachments.map(\.schemaName) == ["archive"])
            await #expect(throws: SQLiteError.self) {
                try await session.attach(SQLiteAttachment(schemaName: "Archive", fileBookmark: other.fileBookmark, path: other.path))
            }
            try await session.detach("archive")
            #expect(try await session.databases().map(\.name) == ["main", "temp"])
            await #expect(throws: RelationalStatementError.self) { _ = try await console.execute("SELECT * FROM archive.old") }
            await console.close()
        }
    }
}
