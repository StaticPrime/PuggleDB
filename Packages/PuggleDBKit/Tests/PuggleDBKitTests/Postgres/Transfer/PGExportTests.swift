import Foundation
import Testing
@testable import PuggleDBKit

/// Exports of PostgreSQL rows: each format's text, streamed or copied, and where it goes.
@Suite("PostgreSQL exports")
struct PGExportTests {
    private static let query = PGExportSource.query(sql: "SELECT * FROM orders", database: "shop")

    /// A session whose queries return the orders result, and whose estimates say 3 rows. `reading` sees each query
    /// as it starts.
    private func session(copyOut: @escaping @Sendable (String) -> Data = { _ in Data() },
                         reading: @escaping @Sendable (String) -> Void = { _ in }) -> FakePostgresSession {
        FakePostgresSession(copyOutData: copyOut, respond: { sql, _, _ in
            if sql.contains("reltuples") { return [PGResult.rows(["reltuples"], [["-1"]])] }
            if sql.hasPrefix("SELECT count(*)") { return [PGResult.rows(["count"], [["3"]])] }
            reading(sql)
            return [PGTransferTest.result]
        })
    }

    private func export(_ format: PGExportFormat, from source: PGExportSource = query, session: FakePostgresSession? = nil) async throws -> (String?, TransferReport) {
        let job = PGExportJob(source: source, format: format, destination: .text, batchSize: 2)
        let report = try await job.run(session: session ?? self.session(), stop: TransferStopSignal(), progress: { _ in }, services: PGTransferTest.services())
        return (report.text, report)
    }

    @Test("CSV quotes what must be quoted and tells NULL from an empty string: catches an empty string that comes back as NULL")
    func csv() async throws {
        let (text, report) = try await export(.csv(CSVExportOptions()))
        #expect(text == """
            id,name,total,paid,data,placed
            1,Ada,12.50,t,"{""a"": [1, 2]}",2024-03-01 14:05:00+00
            2,"say ""hi"", ok",,f,,
            3,"",NaN,,"{""b"":
             {""c"": null}}",2024-03-02 00:00:00+00

            """)
        #expect(report.documents == 3 && report.output == nil)

        let options = CSVExportOptions(fields: ["name", "id"], delimiter: ";", lineEnding: .crlf, includesHeader: false, nullStyle: .text)
        let (chosen, _) = try await export(.csv(options))
        #expect(chosen == "Ada;1\r\n\"say \"\"hi\"\", ok\";2\r\n;3\r\n")
        let (nulls, _) = try await export(.csv(CSVExportOptions(fields: ["total"], includesHeader: false, nullStyle: .text)))
        #expect(nulls == "12.50\nnull\nNaN\n")

        await #expect(throws: TransferError.self) { try await self.export(.csv(CSVExportOptions(fields: ["nope"]))) }
    }

    @Test("A table's CSV comes from COPY when its options allow, and the rows are counted from the server's tag: catches a whole table read through a cursor")
    func csvByCopy() async throws {
        let data = Data("1,Ada\n2,\"multi\nline\"\n".utf8)
        let session = self.session(copyOut: { _ in data })
        let job = PGExportJob(source: .relation(PGTransferTest.orders, nil), format: .csv(CSVExportOptions(includesHeader: false)), destination: .text)
        let report = try await job.run(session: session, stop: TransferStopSignal(), progress: { _ in }, services: PGTransferTest.services())
        #expect(report.text == "1,Ada\n2,\"multi\nline\"\n")
        #expect(session.executed.map(\.sql).contains("COPY (SELECT * FROM public.orders) TO STDOUT WITH (FORMAT csv, HEADER false, DELIMITER ',', NULL '')"))

        let tabs = PGExportJob(source: .relation(PGTransferTest.orders, PGTableQuery(relation: PGTransferTest.orders, whereClause: "total > 10")),
                               format: .csv(CSVExportOptions(fields: ["id", "Name"], delimiter: "\t", nullStyle: .text)), destination: .text)
        _ = try await tabs.run(session: session, stop: TransferStopSignal(), progress: { _ in }, services: PGTransferTest.services())
        #expect(session.executed.map(\.sql).contains(
            "COPY (SELECT id, \"Name\" FROM (SELECT * FROM public.orders WHERE total > 10) AS puggledb_export) TO STDOUT WITH (FORMAT csv, HEADER true, DELIMITER E'\\t', NULL 'null')"
        ))
        #expect(session.executed.map(\.sql).contains("SELECT count(*) FROM public.orders WHERE total > 10"))

        // A delimiter of two characters, or Windows line endings, can't be COPY's: the rows are streamed.
        let before = session.executed.count
        _ = try await PGExportJob(source: .relation(PGTransferTest.orders, nil), format: .csv(CSVExportOptions(delimiter: "||")), destination: .text)
            .run(session: session, stop: TransferStopSignal(), progress: { _ in }, services: PGTransferTest.services())
        #expect(session.executed.dropFirst(before).map(\.sql).contains("SELECT * FROM public.orders"))
        #expect(!session.executed.dropFirst(before).contains { $0.sql.hasPrefix("COPY") })
    }

    @Test("JSON writes numbers, booleans and jsonb as such and the rest as strings, a line per row or as an array: catches NaN written as a bare word")
    func json() async throws {
        let (lines, _) = try await export(.json(lines: true, pretty: true))
        #expect(lines == """
            {"id":1,"name":"Ada","total":12.50,"paid":true,"data":{"a":[1,2]},"placed":"2024-03-01 14:05:00+00"}
            {"id":2,"name":"say \\"hi\\", ok","total":null,"paid":false,"data":null,"placed":null}
            {"id":3,"name":"","total":"NaN","paid":null,"data":{"b":{"c":null}},"placed":"2024-03-02 00:00:00+00"}

            """)
        let (array, _) = try await export(.json(lines: false, pretty: false))
        #expect(array?.hasPrefix("[{\"id\":1,") == true && array?.hasSuffix("\"2024-03-02 00:00:00+00\"}]\n") == true)
        let rows = try JSONSerialization.jsonObject(with: Data((array ?? "").utf8)) as? [[String: Any]]
        #expect(rows?.count == 3 && rows?[1]["total"] is NSNull)

        let preview = PGExportPreview.text(columns: Array(PGTransferTest.columns.prefix(2)), rows: [["1", "Ada"]], format: .json(lines: false, pretty: true))
        #expect(preview == "[\n  {\n    \"id\": 1,\n    \"name\": \"Ada\"\n  }\n]\n")
        #expect(PGExportPreview.text(columns: [], rows: [], format: .json(lines: false, pretty: true)) == "[]\n")
    }

    @Test("INSERT statements hold several rows each, with quoted names and literals typed for their columns: catches a timestamp written as a bare string")
    func inserts() async throws {
        let (text, _) = try await export(.sqlInserts(table: nil, rowsPerStatement: 2), from: .relation(PGTransferTest.orders, nil))
        #expect(text == """
            INSERT INTO public.orders (id, name, total, paid, data, placed) VALUES
              (1, 'Ada', 12.50, true, '{"a": [1, 2]}'::jsonb, '2024-03-01 14:05:00+00'::timestamp with time zone),
              (2, 'say "hi", ok', NULL, false, NULL, NULL);
            INSERT INTO public.orders (id, name, total, paid, data, placed) VALUES
              (3, '', 'NaN'::numeric(10,2), NULL, '{"b":
             {"c": null}}'::jsonb, '2024-03-02 00:00:00+00'::timestamp with time zone);

            """)
        let named = PGRelationRef(database: "shop", schema: "Sales", name: "Order Lines")
        let (other, _) = try await export(.sqlInserts(table: named, rowsPerStatement: 10))
        #expect(other?.hasPrefix("INSERT INTO \"Sales\".\"Order Lines\" (id,") == true)
        let rows = PGExportJob(source: .rows(columns: [PGTransferTest.column("user", PGTypeOID.text, "")], rows: [["it's"]], name: "picked"),
                               format: .sqlInserts(table: nil, rowsPerStatement: 1), destination: .text)
        let report = try await rows.run(session: session(), stop: TransferStopSignal(), progress: { _ in }, services: PGTransferTest.services())
        #expect(report.text == "INSERT INTO picked (\"user\") VALUES\n  ('it''s');\n")
    }

    @Test("A job that can't run says why before it starts: catches several tables written over one file")
    func problems() {
        func problem(_ source: PGExportSource, _ format: PGExportFormat = .csv(CSVExportOptions()), _ destination: ExportDestination = .text) -> String? {
            PGExportJob(source: source, format: format, destination: destination).problem
        }
        let two = PGExportSource.relations([PGTransferTest.orders, PGTransferTest.lines])
        #expect(problem(.relations([])) == "Choose at least one table to export.")
        #expect(problem(two, .csv(CSVExportOptions()), .file(URL(fileURLWithPath: "/tmp/x.csv"))) == "Several tables go to a folder, a file for each.")
        #expect(problem(two) == "Several tables can’t be copied as text. Export them to a folder.")
        #expect(problem(two, .csv(CSVExportOptions()), .folder(URL(fileURLWithPath: "/tmp"))) == nil)
        #expect(problem(Self.query, .sqlInserts(table: nil, rowsPerStatement: 100))?.hasPrefix("Name the table") == true)
        #expect(problem(Self.query, .csv(CSVExportOptions(delimiter: "\""))) == "The CSV delimiter can’t hold a quote or a line break.")
        #expect(problem(.query(sql: "  ", database: "shop")) == "The query is empty.")
        #expect(PGExportFormat.csv(CSVExportOptions(delimiter: "\t")).fileExtension == "tsv")
        #expect(PGExportFormat.json(lines: true, pretty: false).fileExtension == "jsonl")
    }

    @Test("A folder gets a file per table, named schema.table, with the database first when two share a name: catches one table's file written over another's")
    func folder() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archived = PGRelationRef(database: "archive", schema: "public", name: "orders")
        let job = PGExportJob(source: .relations([PGTransferTest.orders, PGTransferTest.lines, archived, PGTransferTest.orders]), format: .json(lines: true, pretty: false),
                              destination: .folder(folder))
        let log = ProgressLog()
        let report = try await job.run(session: session(), stop: TransferStopSignal(), progress: log.callback, services: PGTransferTest.services())
        #expect(try TransferTest.fileNames(in: folder) == ["archive.public.orders.jsonl", "public.lines.jsonl", "shop.public.orders.jsonl"])
        #expect(report.parts.map(\.name) == ["public.orders", "public.lines", "public.orders"])
        #expect(report.documents == 9 && report.output == folder)
        #expect(log.all.first?.expectedDocuments == 9 && log.last?.documents == 9)
    }

    @Test("A file appears only when its export finishes: a stopped export leaves none and keeps the files it finished: catches a half-written file")
    func stopping() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.csv")
        let stop = TransferStopSignal()
        let job = PGExportJob(source: Self.query, format: .csv(CSVExportOptions()), destination: .file(file), batchSize: 1)
        let report = try await job.run(session: session(reading: { _ in stop.stop() }), stop: stop, progress: { _ in }, services: PGTransferTest.services())
        #expect(report.wasStopped && report.output == nil)
        #expect(try TransferTest.fileNames(in: folder).isEmpty)

        let finished = try await PGExportJob(source: Self.query, format: .csv(CSVExportOptions()), destination: .file(file))
            .run(session: session(), stop: TransferStopSignal(), progress: { _ in }, services: PGTransferTest.services())
        #expect(finished.output == file && !finished.wasStopped)
        #expect(try String(contentsOf: file, encoding: .utf8).hasPrefix("id,name,total"))

        // In a folder, the files finished before the stop stay.
        let several = TransferStopSignal()
        let parts = PGExportJob(source: .relations([PGTransferTest.orders, PGTransferTest.lines]), format: .json(lines: true, pretty: false),
                                destination: .folder(folder), batchSize: 1)
        let stopping = session(reading: { sql in if sql.contains("lines") { several.stop() } })
        let stopped = try await parts.run(session: stopping, stop: several, progress: { _ in }, services: PGTransferTest.services())
        #expect(stopped.wasStopped && stopped.documents == 3)
        #expect(try TransferTest.fileNames(in: folder) == ["orders.csv", "public.orders.jsonl"])
    }

    @Test("An export format reads back as it was saved: catches a task's format lost on its way through the tasks' file")
    func coding() throws {
        let formats: [PGExportFormat] = [
            .csv(CSVExportOptions(fields: ["a"], delimiter: ";", lineEnding: .crlf, includesHeader: false, nullStyle: .text)),
            .json(lines: true, pretty: false),
            .sqlInserts(table: PGTransferTest.orders, rowsPerStatement: 50),
            .sqlInserts(table: nil, rowsPerStatement: 1),
        ]
        for format in formats {
            #expect(try JSONDecoder().decode(PGExportFormat.self, from: JSONEncoder().encode(format)) == format)
        }
    }
}
