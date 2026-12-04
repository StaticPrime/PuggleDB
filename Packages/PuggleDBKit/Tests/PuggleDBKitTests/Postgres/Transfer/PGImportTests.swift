import Foundation
import Testing
@testable import PuggleDBKit

/// Imports of CSV and JSON files into PostgreSQL tables: previews with guessed types, copies and INSERT batches.
@Suite("PostgreSQL imports")
struct PGImportTests {
    private static let csv = PGImportFormat.csv(delimiter: ",", hasHeader: true, nullText: "")

    private func file(_ text: String, name: String = "rows.csv") throws -> (URL, URL) {
        let folder = try TransferTest.temporaryFolder()
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return (folder, url)
    }

    /// `public.orders` with id, name and a generated column, which an import never writes.
    private static let ordersColumns = PGTableDetails(
        relation: PGRelation(ref: PGTransferTest.orders, kind: .table),
        columns: [
            PGTransferTest.info("id", 1, PGTypeOID.int4, "integer"),
            PGTransferTest.info("name", 2, PGTypeOID.text, "text"),
            PGTransferTest.info("tags", 3, 1009, "text[]"),
            PGTransferTest.info("doc", 5, PGTypeOID.jsonb, "jsonb"),
            PGTransferTest.info("doubled", 4, PGTypeOID.int4, "integer", generated: "(id * 2)"),
        ]
    )

    private func run(_ job: PGImportJob, session: FakePostgresSession, stop: TransferStopSignal = TransferStopSignal(), chunkSize: Int = 5) async throws -> TransferReport {
        try await job.run(session: session, stop: stop, progress: { _ in }, services: PGTransferTest.services(details: [Self.ordersColumns]), chunkSize: chunkSize)
    }

    @Test("A preview names a CSV file's columns and guesses their types from every row it reads: catches a code with leading zeros guessed as a number")
    func previewCSV() throws {
        let (folder, url) = try file("""
            id,big,name,price,active,day,at,uid,doc,code
            1,3000000000,Ada,12.50,true,2024-03-01,2024-03-01 14:05:00+01,a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11,"{""a"":1}",007
            2,4,"",3,f,2024-02-29,2024-03-01T14:05:00Z,A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A12,[1],010
            3,5,,1e3,T,2024-12-31,2024-12-31,,{},

            """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let preview = try PGImportJob.preview(of: url, format: Self.csv, rows: 2)
        #expect(preview.columns.map(\.name) == ["id", "big", "name", "price", "active", "day", "at", "uid", "doc", "code"])
        #expect(preview.columns.map(\.guessedType) == ["integer", "bigint", "text", "numeric", "boolean", "date", "timestamp with time zone", "uuid", "jsonb", "text"])
        #expect(preview.rows.count == 2)
        #expect(preview.rows[1][2] == "")
        let all = try PGImportJob.preview(of: url, format: Self.csv, rows: 10)
        #expect(all.rows.count == 3 && all.rows[2][2] == nil && all.rows[2][9] == nil)

        // Without a header, the columns are numbered; a NULL text other than empty makes empty cells empty strings.
        let numbered = try PGImportJob.preview(of: url, format: .csv(delimiter: "", hasHeader: false, nullText: "NULL"))
        #expect(numbered.columns.first?.name == "column1" && numbered.columns.count == 10)
        #expect(numbered.rows.count == 4 && numbered.rows[3][2] == "")
    }

    @Test("A JSON file's columns are its objects' keys as first found, typed from their JSON values: catches a big number rounded through a double")
    func previewJSON() throws {
        let lines = """
            {"id": 1, "name": "Ada", "tags": ["a", "b"], "meta": {"x": 1}, "when": "2024-03-01", "n": 12345678901234567890.50}
            {"id": 2, "flag": true, "name": null, "when": "2024-03-02"}
            """
        let (folder, url) = try file(lines, name: "rows.jsonl")
        defer { try? FileManager.default.removeItem(at: folder) }
        for text in [lines, "[\n" + lines.replacingOccurrences(of: "}\n{", with: "},\n{") + "\n]"] {
            try Data(text.utf8).write(to: url)
            let preview = try PGImportJob.preview(of: url, format: .json)
            #expect(preview.columns.map(\.name) == ["id", "name", "tags", "meta", "when", "n", "flag"])
            #expect(preview.columns.map(\.guessedType) == ["integer", "text", "jsonb", "jsonb", "date", "numeric", "boolean"])
            #expect(preview.rows == [
                ["1", "Ada", "[\"a\",\"b\"]", "{\"x\":1}", "2024-03-01", "12345678901234567890.50", nil],
                ["2", nil, nil, nil, "2024-03-02", nil, "true"],
            ])
        }
    }

    @Test("A copy goes in one transaction, columns matched by name, in COPY's text format: catches a tab in a value splitting it in two")
    func copyByName() async throws {
        let (folder, url) = try file("name,id,ignored\nAda,1,x\n\"tab\tand\\back\",2,y\n,3,z\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = FakePostgresSession()
        let report = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders, truncatesFirst: true), session: session)
        #expect(session.executed.map(\.sql) == ["BEGIN", "TRUNCATE public.orders", "COPY public.orders (name, id) FROM STDIN", "COMMIT"])
        #expect(PGTransferTest.copied(session, "COPY") == "Ada\t1\ntab\\tand\\\\back\t2\n\\N\t3\n")
        #expect(report.documents == 3 && report.failed == 0)
    }

    @Test("A new table is made from the file's columns and guessed types, in the import's transaction: catches a table left behind by a failed import")
    func createsTable() async throws {
        let (folder, url) = try file("id,name\n1,Ada\n2,Grace\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = FakePostgresSession()
        let target = PGRelationRef(database: "shop", schema: "public", name: "New People")
        _ = try await run(PGImportJob(file: url, format: Self.csv, target: target, createsTable: true), session: session)
        #expect(session.executed.map(\.sql) == ["BEGIN", "CREATE TABLE public.\"New People\" (id integer, name text)", "COPY public.\"New People\" (id, name) FROM STDIN", "COMMIT"])

        let chosen = FakePostgresSession()
        _ = try await run(PGImportJob(file: url, format: Self.csv, target: target, createsTable: true, createColumns: [("id", "bigint"), ("who", "varchar(20)")],
                                      mapping: ["id", "who"]), session: chosen)
        #expect(chosen.executed.map(\.sql).contains("CREATE TABLE public.\"New People\" (id bigint, who varchar(20))"))
        #expect(PGTransferTest.copied(chosen, "COPY") == "1\tAda\n2\tGrace\n")
    }

    @Test("Columns go by the mapping, or by position when no name matches; a mapping the table can't take is refused before anything's written: catches a generated column written")
    func mapping() async throws {
        let (folder, url) = try file("a,b,c\n1,x,{q}\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let explicit = FakePostgresSession()
        _ = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders, mapping: ["id", nil, "tags"]), session: explicit)
        #expect(explicit.executed.map(\.sql).contains("COPY public.orders (id, tags) FROM STDIN"))
        #expect(PGTransferTest.copied(explicit, "COPY") == "1\t{q}\n")

        let byPosition = FakePostgresSession()
        _ = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders), session: byPosition)
        #expect(byPosition.executed.map(\.sql).contains("COPY public.orders (id, name, tags) FROM STDIN"))

        for mapping: [String?] in [["doubled"], ["nope"], ["id", "id"]] {
            let refused = FakePostgresSession()
            await #expect(throws: TransferError.self) { try await self.run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders, mapping: mapping), session: refused) }
            #expect(refused.executed.isEmpty)
        }
        let readOnly = FakePostgresSession(profile: PostgresProfile(name: "Read", isReadOnly: true))
        await #expect(throws: DatabaseError.readOnly) { try await self.run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders), session: readOnly) }
    }

    @Test("A row the server refuses in a copy names its row in the file, and nothing is written: catches a failure blamed on the wrong row")
    func copyFailure() async throws {
        let (folder, url) = try file("id,name\n1,Ada\n\nx,Grace\n3,Linus\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = FakePostgresSession(checkCopyIn: { _, _ in
            throw PGError(PGNotice(severity: "ERROR", code: "22P02", message: "invalid input syntax for type integer: \"x\"",
                                   context: "COPY orders, line 2, column id: \"x\""))
        }, tracksTransactions: true)
        let report = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders), session: session, chunkSize: 3)
        #expect(report.documents == 0 && report.failed == 1)
        // The blank line is passed over, so the copy's second row is the file's fourth.
        #expect(report.issues.first?.location == "row 4")
        #expect(report.issues.first?.message.hasPrefix("invalid input syntax for type integer: \"x\"") == true)
        #expect(session.executed.map(\.sql).last == "ROLLBACK")

        // A row that doesn't read ends the copy before the server sees it.
        try Data("id,name\n1,Ada\n2,Grace,extra\n".utf8).write(to: url)
        let unread = FakePostgresSession(tracksTransactions: true)
        let ended = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders), session: unread)
        #expect(ended.failed == 1 && ended.issues.first?.location == "row 3")
        #expect(unread.executed.map(\.sql) == ["BEGIN", "COPY public.orders (id, name) FROM STDIN", "ROLLBACK"])
    }

    @Test("INSERT batches go in behind savepoints, and a batch that fails goes in a row at a time, leaving out only the rows refused: catches one bad row losing its batch")
    func inserts() async throws {
        let (folder, url) = try file("id,name\n1,a\n2,b\n3,c\n4,bad\n5,e\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = FakePostgresSession(tracksTransactions: true, respond: { sql, parameters, _ in
            if sql.hasPrefix("INSERT"), parameters.contains("bad") { throw PGError(PGNotice(severity: "ERROR", code: "23514", message: "check failed")) }
            return [PGResult(commandTag: "INSERT 0 1")]
        })
        let report = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders, method: .insert, batchSize: 2), session: session)
        #expect(report.documents == 4 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "row 5", message: "check failed")])
        let statements = session.executed.map(\.sql)
        #expect(statements.first == "BEGIN" && statements.last == "COMMIT")
        #expect(statements.contains("INSERT INTO public.orders (id, name) VALUES ($1, $2), ($3, $4)"))
        #expect(session.executed.first { $0.sql.hasPrefix("INSERT") }?.parameters == ["1", "a", "2", "b"])
        #expect(statements.filter { $0 == "ROLLBACK TO SAVEPOINT puggledb_batch" }.count == 1)
        #expect(statements.filter { $0 == "ROLLBACK TO SAVEPOINT puggledb_row" }.count == 1)
        #expect(statements.filter { $0 == "INSERT INTO public.orders (id, name) VALUES ($1, $2)" }.count == 3)
    }

    @Test("A batch, or a row, that waits longer than lock_timeout for another session’s lock stops the import, with the server’s words and where to find the session: catches a locked batch sent again a row at a time, each row waiting the timeout again, and reported as refused rows")
    func lockTimeout() async throws {
        let (folder, url) = try file("id,name\n1,a\n2,b\n3,locked\n4,d\n5,e\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let stopped = "The import stopped, as another session held a lock it needed for longer than the server waits: canceling statement due to lock timeout. "
            + "Connection ▸ Locks shows which session it is: most often a transaction left open in a console. End its transaction, or stop it there, then import again."
        for (bad, batchSize) in [("", 2), ("b", 3)] {
            let session = FakePostgresSession(tracksTransactions: true, respond: { sql, parameters, _ in
                guard sql.hasPrefix("INSERT") else { return [PGResult(commandTag: "INSERT 0 1")] }
                if parameters.contains(bad) { throw PGError(PGNotice(severity: "ERROR", code: "23514", message: "check failed")) }
                if parameters.contains("locked") { throw PGError(PGNotice(severity: "ERROR", code: "55P03", message: "canceling statement due to lock timeout")) }
                return [PGResult(commandTag: "INSERT 0 1")]
            })
            let error = await #expect(throws: TransferError.self) {
                _ = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders, method: .insert, batchSize: batchSize), session: session)
            }
            #expect(error?.message == stopped, "\(error?.message ?? "")")
            // Two batches, or a batch with a bad row then its rows to the locked one; nothing after it, and nothing kept.
            let statements = session.executed.map(\.sql)
            #expect(statements.filter { $0.hasPrefix("INSERT") }.count == (bad.isEmpty ? 2 : 4) && statements.last == "ROLLBACK", "\(statements)")
        }
    }

    @Test("A JSON value going into a jsonb column goes as JSON, a string in its quotes: catches a string that jsonb can't read")
    func jsonIntoJSONB() async throws {
        let (folder, url) = try file("{\"id\": 1, \"doc\": \"just a string\"}\n{\"id\": 2, \"doc\": {\"a\": [1, 2.50]}}\n{\"id\": 3, \"doc\": null}\n", name: "rows.jsonl")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = FakePostgresSession()
        _ = try await run(PGImportJob(file: url, format: .json, target: PGTransferTest.orders), session: session)
        #expect(PGTransferTest.copied(session, "COPY") == "1\t\"just a string\"\n2\t{\"a\":[1,2.50]}\n3\t\\N\n")
    }

    @Test("JSON objects go in by their keys, an array into an array column as its PostgreSQL text: catches a JSON array sent to a text[] column as JSON")
    func json() async throws {
        let (folder, url) = try file("[{\"name\": \"Ada\", \"id\": 1, \"tags\": [\"a\", \"b c\", null]}, {\"id\": 2, \"extra\": true}, 7]", name: "rows.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = FakePostgresSession()
        let report = try await run(PGImportJob(file: url, format: .json, target: PGTransferTest.orders, method: .insert), session: session)
        #expect(session.executed.first { $0.sql.hasPrefix("INSERT") }?.parameters == ["Ada", "1", "{\"a\",\"b c\",NULL}", nil, "2", nil])
        #expect(report.documents == 2 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "item 3", message: "Found “7” where an object should be.")])
    }

    @Test("Stop ends an import between batches, and what went in is committed: catches a stop that throws the rows away")
    func stopping() async throws {
        let (folder, url) = try file("id,name\n1,a\n2,b\n3,c\n4,d\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        let stop = TransferStopSignal()
        let session = FakePostgresSession(respond: { sql, _, _ in
            if sql.hasPrefix("INSERT") { stop.stop() }
            return [PGResult(commandTag: "INSERT 0 1")]
        })
        let report = try await run(PGImportJob(file: url, format: Self.csv, target: PGTransferTest.orders, method: .insert, batchSize: 2), session: session, stop: stop)
        #expect(report.wasStopped && report.documents == 2)
        #expect(session.executed.map(\.sql).last == "COMMIT")
    }
}
