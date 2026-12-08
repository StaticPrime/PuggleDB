import Foundation
import Testing
@testable import PuggleDBKit

/// PartiQL on the run's DynamoDB local, as the console sends it: what the console's grid, literals, paging and wording
/// rely on, checked against DynamoDB's own PartiQL.
@Suite("Live: DynamoDB PartiQL on DynamoDB local", .serialized, .enabled(if: DynamoDBLive.hasLocal), .timeLimit(.minutes(2)))
struct DynamoDBPartiQLLiveTests {
    private func run(_ client: DynamoDBClient, _ statement: String, _ parameters: [DynamoDBValue] = [], limit: Int? = nil, nextToken: String? = nil,
                     returnsItem: Bool = false) async throws -> DynamoDBExecuteStatementReply {
        try await client.send(DynamoDBExecuteStatementRequest(statement: statement, parameters: parameters, nextToken: nextToken, limit: limit,
                                                              returnsItemOnConditionFailure: returnsItem))
    }

    private func refusal(_ body: () async throws -> Void) async -> DynamoDBError? {
        do {
            try await body()
            return nil
        } catch let error as DynamoDBError {
            return error
        } catch {
            return nil
        }
    }

    @Test("items written as PartiQL literals read back exactly, 38-digit numbers too, a page of Limit at a time with NextToken")
    func literalsAndPages() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let client = session.client
            var written: [DynamoDBItem] = []
            for sk in 1...5 {
                let item: DynamoDBItem = ["pk": .string("p-1"), "sk": .number(DynamoDBNumber(sk)),
                                          "big": .number(DynamoDBNumber("12345678901234567890123456789012345678")!),
                                          "note": .string("it's \"quoted\" é"), "tags": .stringSet(["a", "b"]), "sizes": .numberSet([DynamoDBNumber("1.5")!]),
                                          "meta": .map(["ok": .bool(true), "none": .null]), "list": .list([.string("x"), .number(DynamoDBNumber(-3))])]
                let literal = try #require(DynamoDBPartiQLLiteral.text(item))
                _ = try await run(client, "INSERT INTO " + DynamoDBPartiQLLiteral.name(table) + " VALUE " + literal)
                written.append(item)
            }
            var read: [DynamoDBItem] = []
            var token: String?
            var pages = 0
            repeat {
                let reply = try await run(client, "SELECT * FROM " + DynamoDBPartiQLLiteral.name(table) + " WHERE pk = ?", [.string("p-1")], limit: 2,
                                          nextToken: token)
                read += reply.items
                token = reply.nextToken
                pages += 1
            } while token != nil && pages < 10
            #expect(pages >= 3)
            #expect(Set(read) == Set(written))
            #expect(read.first?["big"]?.numberValue?.text == "12345678901234567890123456789012345678")
        }
    }

    @Test("DynamoDB's refusals are the ones the console words: a duplicate INSERT, a failed condition with the item, a key not given whole")
    func refusals() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let client = session.client
            let name = DynamoDBPartiQLLiteral.name(table)
            _ = try await run(client, "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 1, 'total': 10}")
            let duplicate = await refusal { _ = try await run(client, "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 1}") }
            // DynamoDB local names it DuplicateItem; the console words both that and DuplicateItemException.
            #expect(["DuplicateItem", "DuplicateItemException"].contains(duplicate?.code ?? ""), "\(duplicate?.code ?? "")")
            #expect(duplicate?.message.contains("Duplicate primary key exists in table") == true)

            let condition = await refusal {
                _ = try await run(client, "UPDATE \(name) SET total = 20 WHERE pk = 'p-1' AND sk = 1 AND total > 100", returnsItem: true)
            }
            #expect(condition?.isConditionFailure == true)
            #expect(condition?.item?["total"] == .number(DynamoDBNumber(10)))

            let partial = await refusal { _ = try await run(client, "UPDATE \(name) SET total = 20 WHERE pk = 'p-1'") }
            #expect(partial?.code == "ValidationException")
            #expect(partial?.message.contains("Where clause does not contain a mandatory equality on all key attributes") == true)

            let returned = try await run(client, "UPDATE \(name) SET total = 30 WHERE pk = 'p-1' AND sk = 1 RETURNING ALL NEW *")
            #expect(returned.items.first?["total"] == .number(DynamoDBNumber(30)))
        }
    }

    @Test("a batch answers each statement on its own, with errors coded without Exception; a transaction's EXISTS check needs a condition besides the key, and a failed one cancels it with each statement's reason")
    func batchesAndTransactions() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let client = session.client
            let name = DynamoDBPartiQLLiteral.name(table)
            _ = try await run(client, "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 1}")
            let batch = try await client.send(DynamoDBBatchExecuteStatementRequest(statements: [
                DynamoDBParameterizedStatement(statement: "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 1}"),
                DynamoDBParameterizedStatement(statement: "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 2}"),
            ]))
            #expect(batch.responses.count == 2)
            #expect(batch.responses.first?.error?.code == "DuplicateItem")
            #expect(batch.responses.last?.error == nil)

            let keyOnly = await refusal {
                _ = try await client.send(DynamoDBExecuteTransactionRequest(transactStatements: [
                    DynamoDBParameterizedStatement(statement: "EXISTS(SELECT * FROM \(name) WHERE pk = 'p-1' AND sk = 9)"),
                    DynamoDBParameterizedStatement(statement: "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 3}"),
                ]))
            }
            #expect(keyOnly?.code == "ValidationException")
            #expect(keyOnly?.message == "Validation failed in TransactStatements[0]: EXISTS() must contain a single item read with additional condition",
                    "\(keyOnly?.message ?? "")")

            let cancelled = await refusal {
                _ = try await client.send(DynamoDBExecuteTransactionRequest(transactStatements: [
                    DynamoDBParameterizedStatement(statement: "EXISTS(SELECT * FROM \(name) WHERE pk = 'p-1' AND sk = 9 AND attribute_exists(total))"),
                    DynamoDBParameterizedStatement(statement: "INSERT INTO \(name) VALUE {'pk': 'p-1', 'sk': 3}"),
                ]))
            }
            #expect(cancelled?.code == "TransactionCanceledException", "\(cancelled?.message ?? "")")
            #expect(cancelled?.cancellationReasons.map(\.code) == ["ConditionalCheckFailed", "None"])
            let after = try await run(client, "SELECT * FROM \(name) WHERE pk = 'p-1'")
            #expect(after.items.count == 2)
        }
    }

    @Test("rows copied as PartiQL INSERTs run as they are and make the same items")
    func copiedInserts() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let client = session.client
            let items: [DynamoDBItem] = [
                ["pk": .string("p-1"), "sk": .number(DynamoDBNumber(1)), "price": .number(DynamoDBNumber("3.25")!), "name": .string("Squeaky toy")],
                ["pk": .string("p-1"), "sk": .number(DynamoDBNumber(2)), "tags": .stringSet(["x"]), "meta": .map(["n": .null])],
            ]
            let layout = DynamoDBItemColumns(items: items, keys: ["pk", "sk"])
            let columns = layout.columns.map { RelationalColumn(name: $0.name, type: DynamoDBGridValues.columnType($0)) }
            let rows: [RelationalRow] = layout.rows.map { row in row.map { $0.map(DynamoDBItemColumns.cellText) } }
            let statements = DynamoDBGridValues.insertStatements(into: table, columns: columns, rows: rows)
            #expect(statements.count == 2)
            for statement in statements { _ = try await run(client, String(statement.dropLast())) }
            let read = try await run(client, "SELECT * FROM " + DynamoDBPartiQLLiteral.name(table) + " WHERE pk = 'p-1'")
            #expect(Set(read.items) == Set(items))
        }
    }
}
