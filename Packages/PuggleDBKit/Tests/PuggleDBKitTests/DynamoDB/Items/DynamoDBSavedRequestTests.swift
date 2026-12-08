import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB saved queries and tasks")
struct DynamoDBSavedRequestTests {
    @Test("A saved Query keeps every field, makes the request it saves, and reads older saves with defaults: catches a saved query that opens as a Scan or loses its values")
    func savedRequest() throws {
        let saved = DynamoDBSavedRequest(tableName: "orders", indexName: "byCustomer", operation: .query, keyConditionExpression: "#c = :c",
                                         filterExpression: "#s = :s", projectionExpression: "#c, #s", names: ["#c": "customer", "#s": "status"],
                                         values: #"{":c": {"S": "c-1"}, ":s": {"S": "open"}}"#, consistentRead: true, scanIndexForward: false, limit: 25)
        #expect(try JSONDecoder().decode(DynamoDBSavedRequest.self, from: JSONEncoder().encode(saved)) == saved)
        let query = try #require(try saved.queryRequest())
        #expect(query.keyConditionExpression == "#c = :c" && query.scanIndexForward == false)
        #expect(query.options.indexName == "byCustomer" && query.options.limit == 25 && query.options.consistentRead == true)
        #expect(query.options.expressionAttributes.values == [":c": "c-1", ":s": "open"])
        #expect(try saved.scanRequest() == nil)
        #expect(saved.text == """
            Query orders (index byCustomer)
            key: #c = :c
            filter: #s = :s
            projection: #c, #s
            #c = customer
            #s = status
            values: {":c": {"S": "c-1"}, ":s": {"S": "open"}}
            consistent read
            descending
            limit: 25
            """)

        let old = try JSONDecoder().decode(DynamoDBSavedRequest.self, from: Data(#"{"tableName":"orders","operation":"scan"}"#.utf8))
        #expect(old.operation == .scan && old.names.isEmpty && old.values.isEmpty && old.scanIndexForward && old.limit == nil)
        #expect(try old.scanRequest()?.options == DynamoDBReadOptions())
        let unknown = try JSONDecoder().decode(DynamoDBSavedRequest.self, from: Data(#"{"tableName":"orders","operation":"teleport"}"#.utf8))
        #expect(unknown.operation == .query)

        var broken = saved
        broken.values = #"{":c": {"S": 1}}"#
        #expect(throws: DynamoDBValueError.self) { try broken.queryRequest() }
    }

    @Test("Both DynamoDB query bodies are saved under their own kinds and read back, with their text for previews and search")
    func queryBodies() throws {
        let bodies: [QueryBody] = [.dynamoDBPartiQL("SELECT * FROM orders"), .dynamoDBRequest(DynamoDBSavedRequest(tableName: "orders", operation: .scan))]
        for body in bodies {
            let data = try JSONEncoder().encode(body)
            #expect(try JSONDecoder().decode(QueryBody.self, from: data) == body)
        }
        #expect(bodies.map(\.kind) == [.dynamoDBPartiQL, .dynamoDBRequest])
        #expect(bodies.map(\.kind.displayName) == ["DynamoDB PartiQL", "DynamoDB Query or Scan"])
        #expect(bodies.map(\.text) == ["SELECT * FROM orders", "Scan orders"])
        let partiQL = String(decoding: try JSONEncoder().encode(bodies[0]), as: UTF8.self)
        #expect(partiQL.contains(#""kind":"dynamoDBPartiQL""#))
    }

    @Test("DynamoDB tasks are saved under their own kinds, name their connections, say what they do, and fail with a sentence when they can't run")
    func tasks() async throws {
        let source = ConnectionProfile.ID(UUID())
        let target = ConnectionProfile.ID(UUID())
        let jobs: [TaskDefinition.Job] = [
            .dynamoDBExport(DynamoDBExportTask(connectionID: source, tableNames: ["orders"])),
            .dynamoDBImport(DynamoDBImportTask(connectionID: source, tableName: "orders")),
            .dynamoDBCopy(DynamoDBCopyTask(sourceConnectionID: source, targetConnectionID: target, tableNames: ["orders", "pets"])),
            .dynamoDBBackup(DynamoDBBackupTask(connectionID: source)),
            .dynamoDBPartiQL(DynamoDBPartiQLTask(connectionID: source, statements: "SELECT * FROM orders")),
        ]
        let names = [source: "Shop", target: "Analytics"]
        let summaries = jobs.map { TaskDefinition(name: "t", job: $0).summary(connectionName: { names[$0] }) }
        #expect(summaries == ["Export orders from Shop", "Import a file into orders on Shop", "Copy 2 tables from Shop into Analytics",
                              "Back up every table on Shop", "Run 1 PartiQL statement on Shop"])
        for job in jobs {
            let task = TaskDefinition(name: "Nightly", job: job)
            #expect(try JSONDecoder().decode(TaskDefinition.self, from: JSONEncoder().encode(task)) == task)
        }
        #expect(TaskDefinition(name: "t", job: jobs[2]).connectionIDs == [source, target])
        let run = await TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }).run(TaskDefinition(name: "t", job: jobs[0]), scheduled: false)
        guard case .failed(let reason) = run.outcome else {
            Issue.record("The export ran.")
            return
        }
        #expect(reason == "The task has no file or folder to export to.")
    }
}
