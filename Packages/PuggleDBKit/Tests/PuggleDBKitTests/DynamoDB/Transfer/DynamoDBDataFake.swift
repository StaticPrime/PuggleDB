import Foundation
@testable import PuggleDBKit

/// A small DynamoDB in memory for the data area's tests, answering through an exchange: tables with keys, indexes and
/// items (Scan a few items a page, BatchWriteItem refusing a batch with the same key twice and leaving items
/// unprocessed when asked, PutItem with `attribute_not_exists`), CreateTable (CREATING for one read), on-demand backups
/// (made AVAILABLE when they're read), PartiQL (a SELECT reads the whole table, anything else succeeds), and Amazon S3 objects for GetObject.
final class DynamoDBDataFake: Sendable {
    struct Table: Sendable {
        var name: String
        var keys: [(name: String, type: String, keyType: String)]
        var items: [DynamoDBItem] = []
        var status = "ACTIVE"
        var billing = "PAY_PER_REQUEST"
        var indexes: [String] = []
        var reads = 0
    }

    struct State: Sendable {
        var tables: [String: Table] = [:]
        var backups: [(arn: String, name: String, table: String, status: String, created: Double)] = []
        var objects: [String: Data] = [:]
        /// BatchWriteItem leaves this many items unprocessed, once each.
        var unprocessedOnce = 0
        var scanPage = 2
        var clock = 1_700_000_000.0
        /// Each ExecuteStatement's statement, as sent.
        var statements: [String] = []
    }

    let state: LockedValue<State>

    init(_ tables: [Table] = []) {
        var state = State()
        for table in tables { state.tables[table.name] = table }
        self.state = LockedValue(state)
    }

    /// The orders table: a partition key `pk` (S), and `count` items.
    static func orders(_ count: Int, name: String = "orders") -> Table {
        Table(name: name, keys: [("pk", "S", "HASH")], items: (1...max(count, 1)).prefix(count).map { ["pk": .string("p-\($0)"), "n": .number(DynamoDBNumber($0))] })
    }

    var exchange: DynamoDBScriptedExchange {
        DynamoDBScriptedExchange { [self] request in answer(request) }
    }

    func client() -> DynamoDBClient {
        DynamoDBUnitTest.client(exchange)
    }

    func session() -> DynamoDBSession {
        let client = client()
        return DynamoDBSession(profile: client.profile, client: client)
    }

    func items(_ table: String) -> [DynamoDBItem] {
        state.value.tables[table]?.items ?? []
    }

    // MARK: Answers

    private func answer(_ request: DynamoDBExchangeRequest) -> DynamoDBExchangeReply {
        if request.service == .s3 {
            let key = String(request.url.path.drop { $0 == "/" })
            guard let data = state.value.objects[key] else {
                return DynamoDBExchangeReply(status: 404, body: Data("<Error><Code>NoSuchKey</Code><Message>No such key.</Message></Error>".utf8))
            }
            return DynamoDBExchangeReply(body: data)
        }
        guard let body = try? DynamoDBJSON.parse(request.body) else { return .error("SerializationException", "Bad JSON.") }
        let tableName = body.wireMember("TableName")?.wireString ?? ""
        return state.withLock { state -> DynamoDBExchangeReply in
            switch request.operation {
            case "DescribeTable":
                guard var table = state.tables[tableName] else { return .error("ResourceNotFoundException", "Requested resource not found") }
                table.reads += 1
                if table.status == "CREATING", table.reads > 1 { table.status = "ACTIVE" }
                state.tables[tableName] = table
                return .json(#"{"Table":"# + Self.describe(table) + "}")
            case "CreateTable":
                guard state.tables[tableName] == nil else { return .error("ResourceInUseException", "Table already exists: \(tableName)") }
                let types = Dictionary((body.wireMember("AttributeDefinitions")?.wireArray ?? []).map {
                    ($0.wireMember("AttributeName")?.wireString ?? "", $0.wireMember("AttributeType")?.wireString ?? "")
                }) { first, _ in first }
                let keys = (body.wireMember("KeySchema")?.wireArray ?? []).map {
                    let name = $0.wireMember("AttributeName")?.wireString ?? ""
                    return (name, types[name] ?? "S", $0.wireMember("KeyType")?.wireString ?? "HASH")
                }
                let indexes = (body.wireMember("GlobalSecondaryIndexes")?.wireArray ?? []).compactMap { $0.wireMember("IndexName")?.wireString }
                let table = Table(name: tableName, keys: keys, status: "CREATING", billing: body.wireMember("BillingMode")?.wireString ?? "PROVISIONED",
                                  indexes: indexes)
                state.tables[tableName] = table
                return .json(#"{"TableDescription":"# + Self.describe(table) + "}")
            case "Scan":
                guard let table = state.tables[tableName] else { return .error("ResourceNotFoundException", "Requested resource not found") }
                var start = 0
                if let key = try? body.wireMember("ExclusiveStartKey").flatMap({ try DynamoDBJSON.item($0, path: "") }),
                   let index = table.items.firstIndex(where: { $0.only(table.keys.map(\.name)) == key }) {
                    start = index + 1
                }
                let limit = body.wireMember("Limit")?.wireInt ?? state.scanPage
                let page = Array(table.items.dropFirst(start).prefix(limit))
                let last = start + page.count < table.items.count ? page.last?.only(table.keys.map(\.name)) : nil
                let items = page.map { DynamoDBJSON.text($0) }.joined(separator: ",")
                return .json(#"{"Items":["# + items + #"],"Count":\#(page.count),"ScannedCount":\#(page.count)"#
                    + (last.map { #","LastEvaluatedKey":"# + DynamoDBJSON.text($0) } ?? "") + "}")
            case "BatchWriteItem":
                guard case .object(let tables) = body.wireMember("RequestItems") ?? .null else { return .error("ValidationException", "No items.") }
                var unprocessed: [String] = []
                for member in tables {
                    guard var table = state.tables[member.key] else { return .error("ResourceNotFoundException", "Requested resource not found") }
                    let writes = member.value.wireArray ?? []
                    let items = writes.compactMap { try? $0.wireMember("PutRequest")?.wireMember("Item").flatMap { try DynamoDBJSON.item($0, path: "") } }
                    let keys = items.map { $0.only(table.keys.map(\.name)) }
                    if Set(keys).count != keys.count { return .error("ValidationException", "Provided list of item keys contains duplicates") }
                    if items.contains(where: { $0["bad"] != nil }) {
                        return .error("ValidationException", "One or more parameter values were invalid: an item is bad")
                    }
                    for (index, item) in items.enumerated() {
                        if state.unprocessedOnce > 0, index == items.count - 1 {
                            state.unprocessedOnce -= 1
                            unprocessed.append(#"{"PutRequest":{"Item":"# + DynamoDBJSON.text(item) + "}}")
                            continue
                        }
                        Self.put(item, into: &table)
                    }
                    state.tables[member.key] = table
                }
                let leftover = unprocessed.isEmpty ? "{}" : #"{"\#(tables[0].key)":["# + unprocessed.joined(separator: ",") + "]}"
                return .json(#"{"UnprocessedItems":"# + leftover + #","ConsumedCapacity":[{"TableName":"x","CapacityUnits":1}]}"#)
            case "PutItem":
                guard var table = state.tables[tableName], let item = try? body.wireMember("Item").flatMap({ try DynamoDBJSON.item($0, path: "") }) else {
                    return .error("ResourceNotFoundException", "Requested resource not found")
                }
                if item["bad"] != nil { return .error("ValidationException", "One or more parameter values were invalid: an item is bad") }
                let key = item.only(table.keys.map(\.name))
                if body.wireMember("ConditionExpression") != nil, table.items.contains(where: { $0.only(table.keys.map(\.name)) == key }) {
                    return .error("ConditionalCheckFailedException", "The conditional request failed")
                }
                Self.put(item, into: &table)
                state.tables[tableName] = table
                return .json("{}")
            case "ExecuteStatement":
                let statement = body.wireMember("Statement")?.wireString ?? ""
                state.statements.append(statement)
                guard statement.uppercased().hasPrefix("SELECT") else { return .json("{}") }
                guard let table = state.tables[DynamoDBExportSource.tableName(inStatement: statement) ?? ""] else {
                    return .error("ResourceNotFoundException", "Requested resource not found")
                }
                return .json(#"{"Items":["# + table.items.map { DynamoDBJSON.text($0) }.joined(separator: ",") + "]}")
            case "ListTables":
                return .json(#"{"TableNames":["# + state.tables.keys.sorted().map { "\"\($0)\"" }.joined(separator: ",") + "]}")
            case "CreateBackup":
                guard state.tables[tableName] != nil else { return .error("TableNotFoundException", "Table not found: \(tableName)") }
                state.clock += 60
                let arn = "arn:aws:dynamodb:us-east-1:123456789012:table/\(tableName)/backup/\(state.backups.count + 1)"
                let name = body.wireMember("BackupName")?.wireString ?? ""
                state.backups.append((arn, name, tableName, "CREATING", state.clock))
                return .json(#"{"BackupDetails":{"BackupArn":"\#(arn)","BackupName":"\#(name)","BackupStatus":"CREATING","BackupType":"USER"}}"#)
            case "DescribeBackup":
                let arn = body.wireMember("BackupArn")?.wireString ?? ""
                guard let index = state.backups.firstIndex(where: { $0.arn == arn }) else { return .error("BackupNotFoundException", "No backup.") }
                state.backups[index].status = "AVAILABLE"
                let backup = state.backups[index]
                return .json(#"{"BackupDescription":{"BackupDetails":{"BackupArn":"\#(arn)","BackupName":"\#(backup.name)","BackupStatus":"\#(backup.status)"},"#
                    + #""SourceTableDetails":{"TableName":"\#(backup.table)"}}}"#)
            case "ListBackups":
                let entries = state.backups.filter { tableName.isEmpty || $0.table == tableName }.map {
                    #"{"BackupArn":"\#($0.arn)","BackupName":"\#($0.name)","TableName":"\#($0.table)","BackupStatus":"\#($0.status)","#
                        + #""BackupType":"USER","BackupCreationDateTime":\#($0.created)}"#
                }
                return .json(#"{"BackupSummaries":["# + entries.joined(separator: ",") + "]}")
            case "DeleteBackup":
                let arn = body.wireMember("BackupArn")?.wireString ?? ""
                state.backups.removeAll { $0.arn == arn }
                return .json(#"{"BackupDescription":{}}"#)
            default:
                return .error("UnknownOperationException", "The fake doesn't answer \(request.operation).")
            }
        }
    }

    private static func put(_ item: DynamoDBItem, into table: inout Table) {
        let key = item.only(table.keys.map(\.name))
        if let index = table.items.firstIndex(where: { $0.only(table.keys.map(\.name)) == key }) {
            table.items[index] = item
        } else {
            table.items.append(item)
        }
    }

    private static func describe(_ table: Table) -> String {
        let keys = table.keys.map { #"{"AttributeName":"\#($0.name)","KeyType":"\#($0.keyType)"}"# }.joined(separator: ",")
        let types = (table.keys.map { #"{"AttributeName":"\#($0.name)","AttributeType":"\#($0.type)"}"# }
            + (table.indexes.isEmpty ? [] : [#"{"AttributeName":"n","AttributeType":"N"}"#])).joined(separator: ",")
        let indexes = table.indexes.map {
            #"{"IndexName":"\#($0)","KeySchema":[{"AttributeName":"n","KeyType":"HASH"}],"Projection":{"ProjectionType":"ALL"},"IndexStatus":"ACTIVE"}"#
        }.joined(separator: ",")
        return #"{"TableName":"\#(table.name)","TableStatus":"\#(table.status)","KeySchema":[\#(keys)],"AttributeDefinitions":[\#(types)],"#
            + #""ItemCount":\#(table.items.count),"TableArn":"arn:aws:dynamodb:us-east-1:123456789012:table/\#(table.name)","#
            + #""BillingModeSummary":{"BillingMode":"\#(table.billing)"}"# + (indexes.isEmpty ? "" : #","GlobalSecondaryIndexes":[\#(indexes)]"#) + "}"
    }
}
