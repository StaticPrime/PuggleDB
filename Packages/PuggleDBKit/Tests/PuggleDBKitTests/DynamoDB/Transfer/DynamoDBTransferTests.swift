import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB exports, imports and copies", .timeLimit(.minutes(1)))
struct DynamoDBTransferTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dynamodb-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func quickWaiter(_ client: DynamoDBClient) -> DynamoDBStatusWaiter {
        var waiter = DynamoDBStatusWaiter(client: client)
        waiter.sleep = { _ in }
        return waiter
    }

    @Test("CSV cells: detected types, the table's key types, quoted empty strings, sets and JSON, and what's refused: catches \"007\" read as the number 7")
    func csvCells() throws {
        func value(_ text: String, quoted: Bool = false, _ type: DynamoDBCSVColumnType = .detect, key: DynamoDBValueType? = nil,
                   empty: DynamoDBCSVEmptyCells = .omit) throws -> DynamoDBValue? {
            try DynamoDBCSVCells.value(text, quoted: quoted, type: type, keyType: key, emptyCells: empty)
        }
        #expect(try value("12.50") == .number(try #require(DynamoDBNumber("12.50"))))
        #expect(try value("007") == .string("007") && (try value("+5")) == .string("+5") && (try value("1.")) == .string("1."))
        #expect(try value("12", quoted: true) == .string("12"))
        #expect(try value("true") == .bool(true) && (try value("True")) == .string("True"))
        #expect(try value("") == nil && (try value("", quoted: true)) == .string(""))
        #expect(try value("", empty: .null) == .null && (try value("", empty: .emptyString)) == .string(""))
        #expect(try value("12", key: .string) == .string("12"))
        #expect(try value("12", key: .number) == .number(DynamoDBNumber(12)))
        #expect(throws: DynamoDBValueError.self) { try value("abc", key: .number) }
        #expect(throws: DynamoDBValueError.self) { try value("", key: .string) }
        #expect(try value("a;b", .stringSet) == .stringSet(["a", "b"]))
        #expect(try value(#"[1, 2]"#, .numberSet) == .numberSet([DynamoDBNumber(1), DynamoDBNumber(2)]))
        #expect(throws: DynamoDBValueError.self) { try value("a;a", .stringSet) }
        #expect(try value(#"{"a":[1,"x"]}"#, .json) == .map(["a": .list([1, "x"])]))
        #expect(try value(#"{"BS":["AQ=="]}"#, .dynamoDBJSON) == .binarySet([Data([1])]))
        #expect(try value("yes", .boolean) == .bool(true) && (try value("x", .skip)) == nil)
        #expect(DynamoDBCSVCells.quoted("a,b", delimiter: ",", isEmptyString: false) == #""a,b""#)
        #expect(DynamoDBCSVCells.quoted("say \"hi\"", delimiter: ",", isEmptyString: false) == #""say ""hi""""#)
        #expect(DynamoDBCSVCells.quoted("", delimiter: ",", isEmptyString: true) == #""""#)
        #expect(DynamoDBCSVCells.text(.stringSet(["a", "b"])) == #"["a","b"]"#)
        #expect(DynamoDBJSONItems.looksLikeDynamoDBJSON(#"[{"pk": {"S": "a"}}]"#) && !DynamoDBJSONItems.looksLikeDynamoDBJSON(#"{"pk":"a"}"#))
        #expect(DynamoDBJSONItems.looksLikeDynamoDBJSON(#"{"Item":{"pk":{"S":"a"}}}"#))
    }

    @Test("Exports write every page: DynamoDB JSON a line per item, plain JSON as a pretty array, and CSV with the keys first and every attribute found: catches a CSV missing attributes only later items have")
    func exports() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(5)])
        fake.state.withLock { state in
            state.tables["orders"]?.items[3] = ["pk": "p-4", "note": "a, b", "tags": .stringSet(["x"])]
            state.tables["orders"]?.items[4] = ["pk": "p-5", "n": 5, "empty": ""]
        }
        let session = fake.session()
        let lines = try await DynamoDBExportJob(source: .table("orders"), destination: .text).run(on: session)
        #expect(lines.documents == 5)
        #expect(lines.text?.split(separator: "\n").first == #"{"pk":{"S":"p-1"},"n":{"N":"1"}}"#)
        #expect(lines.text?.split(separator: "\n").count == 5)

        let array = try await DynamoDBExportJob(source: .table("orders"), options: DynamoDBFileOptions(format: .plainJSON, layout: .array, pretty: true),
                                                destination: .text, limit: 2).run(on: session)
        #expect(array.documents == 2)
        #expect(array.text?.hasPrefix("[\n  {\n    ") == true && array.text?.hasSuffix("\n  }\n]\n") == true)
        let parsed = try JSONSerialization.jsonObject(with: Data(try #require(array.text).utf8)) as? [[String: Any]]
        #expect(parsed?.count == 2)

        let csv = try await DynamoDBExportJob(source: .table("orders"), options: DynamoDBFileOptions(format: .csv), destination: .text).run(on: session)
        #expect(csv.text == """
            pk,n,note,tags,empty
            p-1,1,,,
            p-2,2,,,
            p-3,3,,,
            p-4,,"a, b","[""x""]",
            p-5,5,,,""

            """)
        let fixed = try await DynamoDBExportJob(source: .items([["pk": "a", "n": 1]], name: "chosen"),
                                                options: DynamoDBFileOptions(format: .csv, csvDelimiter: ";", csvColumns: ["n", "pk"]), destination: .text)
            .run(on: session)
        #expect(fixed.text == "n;pk\n1;a\n")

        let url = try folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let job = DynamoDBExportJob(source: .table("orders"), destination: .folder(url))
        let written = try await job.run(on: session)
        #expect(written.output == url.appendingPathComponent("orders.json") && FileManager.default.fileExists(atPath: url.appendingPathComponent("orders.json").path))
        let stop = TransferStopSignal()
        stop.stop()
        let stopped = try await DynamoDBExportJob(source: .table("orders"), destination: .file(url.appendingPathComponent("stopped.json"))).run(on: session, stop: stop)
        #expect(stopped.wasStopped && !FileManager.default.fileExists(atPath: url.appendingPathComponent("stopped.json").path))
        #expect(DynamoDBExportSource.tableName(inStatement: #"SELECT * FROM "orders"."by-status" WHERE x = 1"#) == "orders")
        #expect(DynamoDBExportSource.tableName(inStatement: "select pk from orders") == "orders")
    }

    @Test("A statement's export sends the SELECT without its comments, and refuses a statement that changes items before sending anything: catches a DELETE run by the export's preview")
    func statementExports() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(3)])
        let session = fake.session()
        let selected = try await DynamoDBExportJob(source: .statement("-- every order\nSELECT * FROM orders /* all */"), destination: .text).run(on: session)
        #expect(selected.documents == 3 && fake.state.value.statements == ["SELECT * FROM orders"])
        let delete = DynamoDBExportJob(source: .statement("/* tidy */ DELETE FROM orders WHERE pk = 'p-1'"), destination: .text)
        await #expect(throws: TransferError("Only a SELECT’s items can be exported, and “DELETE FROM orders WHERE pk = 'p-1'” isn’t one.")) {
            try await delete.run(on: session)
        }
        #expect(fake.state.value.statements == ["SELECT * FROM orders"] && fake.state.value.tables["orders"]?.items.count == 3)
    }

    @Test("Imports read JSON lines, arrays, export lines and gzip, never send one key twice in a batch, and find the one bad item of a refused batch: catches a whole batch failed for one item")
    func jsonImports() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(0)])
        fake.state.withLock { $0.unprocessedOnce = 1 }
        let session = fake.session()
        var text = (1...30).map { #"{"pk":{"S":"p-\#($0)"}}"# }.joined(separator: "\n")
        text += "\n" + #"{"pk":{"S":"p-30"},"again":{"BOOL":true}}"# + "\n" + #"{"Item":{"pk":{"S":"p-31"}}}"# + "\n" + #"{"pk":{"Q":"x"}}"#
        let report = try await DynamoDBImportJob(input: .text(text), tableName: "orders", format: .dynamoDBJSON).run(on: session)
        #expect(report.documents == 32 && report.failed == 1)
        #expect(report.issues.first?.location == "line 33")
        #expect(fake.items("orders").count == 31 && fake.items("orders").first { $0["pk"] == "p-30" }?["again"] == .bool(true))

        let bad = #"[{"pk":"a"},{"pk":"b","bad":true},{"pk":"c"},{"n":1}]"#
        let refused = try await DynamoDBImportJob(input: .text(bad), tableName: "orders", format: .plainJSON).run(on: session)
        #expect(refused.documents == 2 && refused.failed == 2)
        #expect(refused.issues.map(\.location) == ["item 4", "item 2"])
        #expect(refused.issues[0].message.contains("“pk”"))

        let skipping = try await DynamoDBImportJob(input: .text(#"{"pk":"a","n":2}"# + "\n" + #"{"pk":"zz"}"#), tableName: "orders", format: .plainJSON,
                                                   mode: .skipExisting).run(on: session)
        #expect(skipping.documents == 1 && skipping.skipped == 1 && fake.items("orders").first { $0["pk"] == "a" }?["n"] == nil)

        await #expect(throws: TransferError.self) {
            try await DynamoDBImportJob(input: .text(bad), tableName: "orders", format: .plainJSON, stopsAtFirstError: true).run(on: session)
        }

        let url = try folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("export.json.gz")
        try RedisSampleBinary.gzip(Data((#"{"Item":{"pk":{"S":"gz-1"}}}"# + "\n").utf8)).write(to: file)
        let gzipped = try await DynamoDBImportJob(input: .file(file), tableName: "orders", format: .dynamoDBJSON).run(on: session)
        #expect(gzipped.documents == 1 && fake.items("orders").contains { $0["pk"] == "gz-1" })
    }

    @Test("CSV imports: the delimiter detected, the header's names, each column's type, the key's own type, and a row with too many cells: catches a numeric partition key sent as a number to a string key")
    func csvImports() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.Table(name: "people", keys: [("id", "S", "HASH"), ("age", "N", "RANGE")])])
        let session = fake.session()
        let csv = """
            id;age;name;tags;joined
            007;3;"Pug; the Great";a;b
            008;4;"";;
            009;x;Rex;;
            010;5;Max;;;extra

            """
        let options = DynamoDBCSVImportOptions(types: ["tags": .stringSet, "joined": .string])
        let report = try await DynamoDBImportJob(input: .text(csv), tableName: "people", format: .csv, csv: options).run(on: session)
        #expect(report.documents == 2 && report.failed == 2)
        #expect(report.issues.map(\.location) == ["row 4", "row 5"])
        let items = fake.items("people")
        #expect(items.first?["id"] == .string("007") && items.first?["age"] == .number(DynamoDBNumber(3)))
        #expect(items.first?["name"] == .string("Pug; the Great") && items.first?["tags"] == .stringSet(["a"]) && items.first?["joined"] == .string("b"))
        #expect(items.last?["name"] == .string("") && items.last?["tags"] == nil)
    }

    @Test("A copy makes the missing table with the source's keys and indexes, waits for it, copies every page and sends again what DynamoDB didn't get to; a table of other keys, or itself, isn't copied into: catches items written before the table is ACTIVE")
    func copies() async throws {
        var source = DynamoDBDataFake.orders(7)
        source.indexes = ["by-n"]
        source.billing = "PROVISIONED"
        let fake = DynamoDBDataFake([source, DynamoDBDataFake.Table(name: "other-keys", keys: [("id", "N", "HASH")])])
        fake.state.withLock { $0.unprocessedOnce = 2 }
        let session = fake.session()
        let job = DynamoDBCopyJob(tables: [DynamoDBCopyJob.Table(source: "orders", target: "orders-copy"), DynamoDBCopyJob.Table(source: "orders", target: "other-keys"),
                                           DynamoDBCopyJob.Table(source: "orders")], newTableBillingMode: "PAY_PER_REQUEST")
        let report = try await job.run(from: session, to: session, waiter: quickWaiter(session.client))
        #expect(report.documents == 7 && report.failed == 0)
        #expect(fake.items("orders-copy") == fake.items("orders"))
        let made = try #require(fake.state.value.tables["orders-copy"])
        #expect(made.status == "ACTIVE" && made.indexes == ["by-n"] && made.billing == "PAY_PER_REQUEST")
        #expect(report.parts.map(\.name) == ["orders → orders-copy", "orders → other-keys", "orders"])
        #expect(report.parts[0].problem == nil && report.parts[0].documents == 7)
        #expect(report.parts[1].problem?.contains("has the key id (N), not pk (S)") == true)
        #expect(report.parts[2].problem?.contains("onto itself") == true)

        let kept = DynamoDBCopyJob(tables: [DynamoDBCopyJob.Table(source: "orders", target: "orders-copy")], copiesIntoTablesWithItems: false)
        let left = try await kept.run(from: session, to: session, waiter: quickWaiter(session.client))
        #expect(left.parts.first?.problem?.contains("already has items") == true && left.documents == 0)
        let none = DynamoDBCopyJob(tables: [DynamoDBCopyJob.Table(source: "orders", target: "nowhere")], createsMissingTables: false)
        #expect(try await none.run(from: session, to: session).parts.first?.problem == "There’s no table “nowhere” to copy into.")
    }

    @Test("The capacity pacer waits only when the units used run ahead of the pace, and a share of provisioned capacity sets it")
    func pacing() async throws {
        let waits = LockedValue<[Duration]>([])
        var pacer = DynamoDBCapacityPacer(unitsPerSecond: 10)
        pacer.sleep = { duration in waits.withLock { $0.append(duration) } }
        try await pacer.spend(1)
        try await pacer.spend(19)
        #expect(waits.value.count == 2 && waits.value[1] > .milliseconds(1800))
        var free = DynamoDBCapacityPacer()
        try await free.spend(1000)
        #expect(DynamoDBCapacityPacer.share(0.5, of: 10) == 5 && DynamoDBCapacityPacer.share(0.5, of: nil) == nil && DynamoDBCapacityPacer.share(0.1, of: 4) == 1)
    }

    @Test("The Import sheet's preview: the format a file looks like, a CSV's delimiter, columns and typed cells, and the items that don't read: catches a numeric-looking string key previewed as a number")
    func importPreview() throws {
        let url = try folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let csv = url.appendingPathComponent("orders.csv")
        try Data("pk;n;tags\n007;2;[\"a\"]\nx;y;\n".utf8).write(to: csv)
        #expect(DynamoDBImportJob.detectFormat(.file(csv)) == .csv)
        #expect(DynamoDBImportJob.detectFormat(.text(#"{"pk":{"S":"a"}}"#)) == .dynamoDBJSON)
        #expect(DynamoDBImportJob.detectFormat(.text(#"[{"pk":"a","n":1}]"#)) == .plainJSON)
        #expect(DynamoDBImportJob.detectFormat(.text("pk,n\na,1")) == .csv)

        let table = try DynamoDBDescribeTableRequest.response(from: Data(#"{"Table":{"TableName":"orders","TableStatus":"ACTIVE","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"}]}}"#.utf8))
        var options = DynamoDBCSVImportOptions()
        options.types = ["n": .number]
        let preview = try DynamoDBImportJob.preview(.file(csv), format: .csv, csv: options, table: table)
        #expect(preview.delimiter == ";" && preview.columns == ["pk", "n", "tags"])
        #expect(preview.items.first?["pk"] == .string("007") && preview.items.first?["n"] == .number("2"))
        #expect(preview.items.count == 1 && preview.problems.count == 1 && preview.problems[0].hasPrefix("Row 3, column “n”"))

        let json = try DynamoDBImportJob.preview(.text("{\"pk\":{\"S\":\"a\"}}\n{\"pk\":{\"Q\":1}}\n{\"pk\":{\"S\":\"c\"}}"), format: .dynamoDBJSON, limit: 2)
        #expect(json.items.count == 2 && json.problems.count == 1 && json.problems[0].hasPrefix("Line 2:"))
    }
}
