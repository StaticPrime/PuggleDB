import Foundation
import Testing
@testable import PuggleDBKit

/// Exports of SQL rows through any relational session: CSV, TSV, JSON, JSON Lines and INSERT statements, to a file, a
/// folder or text, streamed a batch at a time.
@Suite("Relational exports", .timeLimit(.minutes(1)))
struct RelationalExportTests {
    private static let orders = RelationalTransferTest.orders
    private static let columns = ["id", "name", "total", "paid", "meta"]
    private static let types = [RelationalTestTypes.int, RelationalTestTypes.nvarchar, RelationalTestTypes.decimal, RelationalTestTypes.bit,
                                RelationalColumnType(name: "json", category: .json)]
    private static let rows: [RelationalRow] = [
        ["1", "Ann", "12.50", "1", #"{"a": [1, 2]}"#],
        ["2", "Bob, Jr.", "0.10", "0", nil],
        ["3", nil, "-7", "1", "[]"],
    ]

    /// A session whose SELECTs of `orders` return the rows above.
    private static func session(dialect: TransferTestDialect = TransferTestDialect(), failing: Bool = false) -> ScriptedRelationalSession {
        RelationalTransferTest.session(dialect: dialect) { sql, _ in
            guard sql.hasPrefix("SELECT") else { return nil }
            if failing { return [.message(Scripted.error("Invalid column name 'nope'.", number: 207))] }
            if sql.hasPrefix("SELECT COUNT_BIG") { return Scripted.resultSet([""], [["2"]], types: [RelationalTestTypes.bigint]) }
            return Scripted.resultSet(columns, rows, types: types)
        }
    }

    private static func text(_ format: RelationalExportFormat, dialect: TransferTestDialect = TransferTestDialect()) async throws -> (String, TransferReport) {
        let job = RelationalExportJob(source: .object(orders, nil), format: format, destination: .text)
        let report = try await job.run(session: session(dialect: dialect))
        return (report.text ?? "", report)
    }

    @Test("CSV quotes what must be quoted and writes NULL as an empty cell under a header: catches values that read back as other values")
    func csv() async throws {
        let (text, report) = try await Self.text(.csv(CSVExportOptions()))
        #expect(text == "id,name,total,paid,meta\n1,Ann,12.50,1,\"{\"\"a\"\": [1, 2]}\"\n2,\"Bob, Jr.\",0.10,0,\n3,,-7,1,[]\n")
        #expect(report.documents == 3)
    }

    @Test("TSV takes a tab, the columns asked for in their order, and Windows line endings: catches a delimiter or column choice that’s ignored")
    func tsv() async throws {
        let options = CSVExportOptions(fields: ["total", "id"], delimiter: "\t", lineEnding: .crlf, nullStyle: .text)
        let (text, _) = try await Self.text(.csv(options))
        #expect(text == "total\tid\r\n12.50\t1\r\n0.10\t2\r\n-7\t3\r\n")
        #expect(RelationalExportFormat.csv(options).fileExtension == "tsv")
        await #expect(throws: TransferError.self) { try await Self.text(.csv(CSVExportOptions(fields: ["nope"]))) }
    }

    @Test("JSON writes numbers, booleans and JSON values as JSON, keeping exact decimals: catches 12.50 written as 12.5 or a JSON column as a string")
    func json() async throws {
        let (pretty, _) = try await Self.text(.json(lines: false, pretty: true))
        #expect(pretty.hasPrefix("[\n  {\n    \"id\": 1,\n    \"name\": \"Ann\",\n    \"total\": 12.50,\n    \"paid\": true,\n    \"meta\": {\n      \"a\": [\n"))
        #expect(pretty.contains("\"name\": \"Bob, Jr.\",\n    \"total\": 0.10,\n    \"paid\": false,\n    \"meta\": null"))
        #expect(pretty.hasSuffix("    \"meta\": []\n  }\n]\n"))
        let (lines, _) = try await Self.text(.json(lines: true, pretty: true))
        #expect(lines.split(separator: "\n") == [
            #"{"id":1,"name":"Ann","total":12.50,"paid":true,"meta":{"a":[1,2]}}"#,
            #"{"id":2,"name":"Bob, Jr.","total":0.10,"paid":false,"meta":null}"#,
            #"{"id":3,"name":null,"total":-7,"paid":true,"meta":[]}"#,
        ])
    }

    @Test("INSERT statements leave out computed columns, keep identity values with the kind’s identity insert, and end each batch with GO: catches a script that can’t run back")
    func inserts() async throws {
        let dialect = TransferTestDialect()
        dialect.tables.add(RelationalTransferTest.ordersTable())
        let session = Self.session(dialect: dialect)
        let job = RelationalExportJob(source: .object(Self.orders, nil), format: .sqlInserts(table: nil, rowsPerStatement: 2), destination: .text)
        let text = try await job.run(session: session).text ?? ""
        #expect(session.sentSQL.contains("SELECT [id], [customer_id], [total] FROM [dbo].[orders]"))
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.first == "SET IDENTITY_INSERT [dbo].[orders] ON;" && lines[1] == "GO")
        #expect(lines[2] == "INSERT INTO [dbo].[orders] ([id], [name], [total], [paid], [meta]) VALUES (1, N'Ann', 12.50, 1, N'{\"a\": [1, 2]}'), (2, N'Bob, Jr.', 0.10, 0, NULL);")
        #expect(lines[4] == "INSERT INTO [dbo].[orders] ([id], [name], [total], [paid], [meta]) VALUES (3, NULL, -7, 1, N'[]');")
        #expect(lines.suffix(2) == ["SET IDENTITY_INSERT [dbo].[orders] OFF;", "GO"])
    }

    @Test("INSERT statements of a query go into the table the format names, and a query without one is refused before it runs: catches INSERT INTO nothing")
    func queryInserts() async throws {
        var dialect = TransferTestDialect()
        dialect.transferBatchSeparator = nil
        let target = RelationalObjectRef(database: "", schema: "archive", name: "orders 2026")
        let session = Self.session(dialect: dialect)
        let job = RelationalExportJob(source: .query(sql: "SELECT * FROM x", database: ""), format: .sqlInserts(table: target, rowsPerStatement: 100), destination: .text)
        let text = try await job.run(session: session).text ?? ""
        #expect(text.hasPrefix("INSERT INTO [archive].[orders 2026] ([id],") && text.hasSuffix("(3, NULL, -7, 1, N'[]');\n"))
        #expect(session.calls.first?.database == "shop")
        let refused = RelationalExportJob(source: .query(sql: "SELECT 1", database: "shop"), format: .sqlInserts(table: nil, rowsPerStatement: 1), destination: .text)
        #expect(refused.problem == "Name the table the INSERT statements write to: a query has no table of its own.")
    }

    @Test("Several tables go to a folder, a file each, named by schema and table (with the database for a name in two databases): catches files overwriting each other")
    func folder() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let other = RelationalObjectRef(database: "archive", schema: "dbo", name: "orders")
            let lines = RelationalObjectRef(database: "shop", schema: "sales", name: "lines")
            let job = RelationalExportJob(source: .objects([Self.orders, other, lines, Self.orders]), format: .csv(CSVExportOptions()), destination: .folder(folder))
            let report = try await job.run(session: Self.session())
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            #expect(names == ["archive.dbo.orders.csv", "sales.lines.csv", "shop.dbo.orders.csv"])
            #expect(report.parts.map(\.name) == ["shop.dbo.orders", "archive.dbo.orders", "shop.sales.lines"] && report.documents == 9)
            #expect(report.output == folder)
        }
    }

    @Test("Progress counts rows against the table’s count, or a filtered tab’s count: catches a progress bar that never moves")
    func progress() async throws {
        let dialect = TransferTestDialect()
        dialect.tables.add(RelationalTransferTest.ordersTable(), rows: 3)
        let seen = LockedValue<[TransferProgress]>([])
        let job = RelationalExportJob(source: .object(Self.orders, nil), format: .csv(CSVExportOptions()), destination: .text)
        _ = try await job.run(session: Self.session(dialect: dialect)) { progress in seen.withLock { $0.append(progress) } }
        #expect(seen.value.first?.expectedDocuments == 3 && seen.value.last?.documents == 3)
        let filtered = RelationalExportJob(source: .object(Self.orders, RelationalTableQuery(object: Self.orders, whereClause: "[total] > 1")),
                                           format: .csv(CSVExportOptions()), destination: .text)
        let session = Self.session(dialect: dialect)
        let filteredSeen = LockedValue<Int?>(nil)
        _ = try await filtered.run(session: session) { progress in filteredSeen.set(progress.expectedDocuments) }
        #expect(filteredSeen.value == 2 && session.sentSQL.contains("SELECT * FROM [dbo].[orders] WHERE [total] > 1"))
    }

    @Test("A stopped export leaves no file, and a refused query fails with the server’s message and no file: catches half-written files that look whole")
    func stopAndFailure() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let file = folder.appendingPathComponent("orders.csv")
            let stop = TransferStopSignal()
            stop.stop()
            let job = RelationalExportJob(source: .object(Self.orders, nil), format: .csv(CSVExportOptions()), destination: .file(file), batchSize: 1)
            let stopped = try await job.run(session: Self.session(), stop: stop)
            #expect(stopped.wasStopped && !FileManager.default.fileExists(atPath: file.path))
            await #expect(throws: RelationalStatementError.self) { try await job.run(session: Self.session(failing: true)) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test("An export whose task is cancelled while rows arrive leaves no file: catches a file with a table’s first rows that looks whole")
    func cancelled() async throws {
        // Cancelled once the columns and the first row have come.
        let session = ScriptedRelationalSession(dialect: TransferTestDialect(), cancelsAfter: 2) { _, _, _ in
            let all = Scripted.resultSet(Self.columns, Self.rows, types: Self.types)
            return [all[0]] + Self.rows.map { .rows(RelationalRowBatch(rows: [$0])) } + [all[2]]
        }
        try await RelationalTransferTest.withFolder { folder in
            let job = RelationalExportJob(source: .query(sql: "SELECT * FROM dbo.orders", database: "shop"), format: .csv(CSVExportOptions()),
                                          destination: .file(folder.appendingPathComponent("orders.csv")), batchSize: 1)
            let export = Task { try await job.run(session: session) }
            await #expect(throws: CancellationError.self) { _ = try await export.value }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(left.isEmpty, "\(left)")
        }
    }

    @Test("A stop between batches keeps the rows so far out of any file: catches a stop that waits for the whole table")
    func stopBetweenBatches() async throws {
        let stop = TransferStopSignal()
        // The stop comes once the query is running, before its second batch.
        let session = RelationalTransferTest.session { sql, _ in
            guard sql.hasPrefix("SELECT") else { return nil }
            stop.stop()
            return Scripted.resultSet(Self.columns, Self.rows, types: Self.types)
        }
        let job = RelationalExportJob(source: .object(Self.orders, nil), format: .csv(CSVExportOptions()), destination: .text, batchSize: 1)
        let report = try await job.run(session: session, stop: stop)
        #expect(report.wasStopped && report.text == nil && report.documents == 0)
    }

    @Test("Jobs that can’t run say why before connecting: catches an export that fails halfway for a reason known up front")
    func problems() {
        func problem(_ source: RelationalExportSource, _ format: RelationalExportFormat = .csv(CSVExportOptions()), _ destination: ExportDestination = .text) -> String? {
            RelationalExportJob(source: source, format: format, destination: destination).problem
        }
        #expect(problem(.objects([])) == "Choose at least one table to export.")
        #expect(problem(.query(sql: "  ", database: "shop")) == "The query is empty.")
        #expect(problem(.object(Self.orders, nil), .csv(CSVExportOptions(delimiter: ""))) == "The CSV delimiter can’t be empty.")
        #expect(problem(.objects([Self.orders, RelationalTransferTest.customers]), .json(lines: true, pretty: false), .file(URL(fileURLWithPath: "/x.json")))
            == "Several tables go to a folder, a file for each.")
        #expect(problem(.objects([Self.orders, RelationalTransferTest.customers])) == "Several tables can’t be copied as text. Export them to a folder.")
        #expect(problem(.object(Self.orders, nil)) == nil)
    }

    @Test("The preview writes rows at hand as the export would, INSERTs into the name given: catches a preview that differs from the file")
    func preview() {
        let columns = zip(Self.columns, Self.types).map { RelationalColumn(name: $0, type: $1) }
        let text = RelationalExportPreview.text(columns: columns, rows: Array(Self.rows.prefix(1)), format: .sqlInserts(table: nil, rowsPerStatement: 10), name: "Picked",
                                                dialect: TransferTestDialect())
        #expect(text == "INSERT INTO [Picked] ([id], [name], [total], [paid], [meta]) VALUES (1, N'Ann', 12.50, 1, N'{\"a\": [1, 2]}');\nGO\n")
        #expect(RelationalExportPreview.text(columns: columns, rows: [], format: .json(lines: false, pretty: false), dialect: TransferTestDialect()) == "[]\n")
    }

    @Test("Rows at hand go to a file named for them without a query: catches selected rows exported by running something")
    func rowsAtHand() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let columns = [RelationalColumn(name: "id", type: RelationalTestTypes.int)]
            let session = Self.session()
            let job = RelationalExportJob(source: .rows(columns: columns, rows: [["1"], ["2"]], name: "picked"), format: .csv(CSVExportOptions()),
                                          destination: .file(folder.appendingPathComponent("picked.csv")))
            let report = try await job.run(session: session)
            #expect(report.documents == 2 && session.calls.isEmpty)
            #expect(try String(contentsOf: folder.appendingPathComponent("picked.csv"), encoding: .utf8) == "id\n1\n2\n")
        }
    }
}
