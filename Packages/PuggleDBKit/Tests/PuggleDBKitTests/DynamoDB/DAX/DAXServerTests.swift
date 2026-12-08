import Foundation
import Testing
@testable import PuggleDBKit

/// A table of books in DynamoDB's JSON, as the in-process cluster's DynamoDB endpoint: DescribeTable, GetItem, PutItem
/// (a condition fails when the item is there), DeleteItem, Query and Scan (a page of `Limit`), UpdateItem and
/// TransactWriteItems with fixed replies, recording each request.
final class DAXBooksEndpoint: Sendable {
    let items = LockedValue<[String: DynamoDBItem]>([:])
    let exchange: DynamoDBScriptedExchange

    init() {
        let items = items
        exchange = DynamoDBScriptedExchange { request in
            let body = (try? DynamoDBJSON.parse(request.body)) ?? .object([])
            func id(_ member: String) -> String? {
                guard let json = body.wireMember(member), let item = try? DynamoDBJSON.item(json, path: "") else { return nil }
                if case .string(let id)? = item["Id"] { return id }
                return nil
            }
            func reply(_ build: (inout DynamoDBWireObject) -> Void) -> DynamoDBExchangeReply {
                var object = DynamoDBWireObject()
                build(&object)
                return DynamoDBExchangeReply(status: 200, headers: ["content-type": "application/x-amz-json-1.0"], body: object.data)
            }
            switch request.operation {
            case "DescribeTable":
                guard body.wireMember("TableName")?.wireString == "Books" else {
                    return .error("ResourceNotFoundException", "Requested resource not found: Table: \(body.wireMember("TableName")?.wireString ?? "") not found")
                }
                return .json(#"{"Table":{"TableName":"Books","TableStatus":"ACTIVE","KeySchema":[{"AttributeName":"Id","KeyType":"HASH"}],"#
                    + #""AttributeDefinitions":[{"AttributeName":"Id","AttributeType":"S"}]}}"#)
            case "GetItem":
                let item = id("Key").flatMap { key in items.withLock { $0[key] } }
                return reply { $0.set("Item", item) }
            case "PutItem":
                guard let json = body.wireMember("Item"), let item = try? DynamoDBJSON.item(json, path: ""), case .string(let key)? = item["Id"] else {
                    return .error("ValidationException", "No item")
                }
                let exists = items.withLock { $0[key] != nil }
                if body.wireMember("ConditionExpression") != nil, exists {
                    return .error("ConditionalCheckFailedException", "The conditional request failed")
                }
                items.withLock { $0[key] = item }
                return .json("{}")
            case "DeleteItem":
                if let key = id("Key") { items.withLock { $0[key] = nil } }
                return .json("{}")
            case "Query", "Scan":
                let all = items.withLock { $0.values.sorted { "\($0["Id"]!)" < "\($1["Id"]!)" } }
                let limit = body.wireMember("Limit")?.wireInt ?? all.count
                let page = Array(all.prefix(limit))
                return reply { object in
                    object.set("Items", RelationalJSONValue.array(page.map { DynamoDBJSON.json($0) }))
                    object.set("Count", page.count)
                    object.set("ScannedCount", page.count)
                    if page.count < all.count, let last = page.last { object.set("LastEvaluatedKey", last.only(["Id"])) }
                }
            case "UpdateItem":
                return .json(#"{"Attributes":{"Year":{"N":"1966"}},"ConsumedCapacity":{"TableName":"Books","CapacityUnits":1.0}}"#)
            case "TransactWriteItems":
                let text = #"{"__type":"com.amazonaws.dynamodb.v20120810#TransactionCanceledException","message":"Transaction cancelled, please refer "#
                    + #"cancellation reasons for specific reasons [ConditionalCheckFailed, None]","CancellationReasons":[{"Code":"ConditionalCheckFailed","#
                    + #""Message":"The conditional request failed","Item":{"Id":{"S":"b1"},"Title":{"S":"Dune"}}},{"Code":"None"}]}"#
                return DynamoDBExchangeReply(status: 400, headers: ["content-type": "application/x-amz-json-1.0"], body: Data(text.utf8))
            default:
                return .error("UnknownOperationException", request.operation)
            }
        }
    }

    /// The JSON body of the last request of an operation.
    func lastBody(_ operation: String) -> NSDictionary? {
        exchange.requests.last { $0.operation == operation }.flatMap { DynamoDBUnitTest.object($0.body) }
    }
}

@Suite("DAX: the in-process cluster and the management API")
struct DAXServerTests {
    static let daxEndpoint = "dax://pugshop.abc123.dax-clusters.us-west-2.amazonaws.com"

    static func daxProfile(readOnly: Bool = false) -> DynamoDBProfile {
        DynamoDBProfile(name: "DAX", deployment: .dax, region: "us-west-2", dax: DynamoDBDAXSettings(clusterEndpoint: daxEndpoint, usesTLS: false),
                        aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: DynamoDBUnitTest.keys.accessKeyID)), isReadOnly: readOnly, maxAttempts: 2)
    }

    static let book: DynamoDBItem = [
        "Id": .string("b1"), "Title": .string("Dune"), "Year": .number(DynamoDBNumber(1965)), "Tags": .list([.string("sf"), .string("classic")]),
        "Info": .map(["Pages": .number(DynamoDBNumber(412))]),
    ]

    // MARK: Expressions read back

    @Test("Compiled expressions read back as the trees they came from")
    func decompiles() throws {
        let values: [String: DynamoDBValue] = [":a": .number(DynamoDBNumber(1)), ":b": .string("x"), ":c": .stringSet(["s"]), ":d": .list([.null]),
                                               ":t": .string("N"), ":z": .number(DynamoDBNumber(0))]
        let conditions = [
            "a = :a AND (b < :b OR NOT attribute_exists(c.d[2]))", "x BETWEEN :a AND :a", "y IN (:a, :b, :c)",
            "begins_with(s, :b) AND contains(l, :b) AND size(m) > :a AND attribute_type(t, :t)", "attribute_not_exists(Id) OR q <> :d",
        ]
        for text in conditions {
            let used = values.filter { text.contains($0.key) }
            let tree = try #require(try DynamoDBExpressions.parse(DynamoDBExpressionTexts(condition: text, values: used)).condition)
            #expect(try DAXExpressionDecompiler.condition(DAXExpressionCompiler.compile(tree)) == tree, "\(text)")
        }
        let update = try #require(try DynamoDBExpressions.parse(DynamoDBExpressionTexts(
            update: "SET a = if_not_exists(a, :z) + :a, l = list_append(l, :d), m.n[1] = :b REMOVE r ADD n :a DELETE s :c",
            values: values.filter { [":z", ":a", ":d", ":b", ":c"].contains($0.key) })).update)
        #expect(try DAXExpressionDecompiler.update(DAXExpressionCompiler.compile(update)) == update)
        let projection = try #require(try DynamoDBExpressions.parse(DynamoDBExpressionTexts(projection: "a, b.c[3], d")).projection)
        #expect(try DAXExpressionDecompiler.projection(DAXExpressionCompiler.compile(projection)) == projection)

        #expect(throws: DAXExpressionDecompiler.Malformed.self) { try DAXExpressionDecompiler.condition([0x83, 0x01, 0x82, 0x63, 0x00, 0x80]) }
        #expect(throws: DAXExpressionDecompiler.Malformed.self) { try DAXExpressionDecompiler.condition([0xFF]) }
        // A variable that isn't in the values.
        #expect(throws: DAXExpressionDecompiler.Malformed.self) {
            try DAXExpressionDecompiler.condition([0x83, 0x01, 0x83, 0x00, 0x82, 0x12, 0x61, 0x61, 0x82, 0x11, 0x05, 0x80])
        }
    }

    // MARK: A DAX connection answered in process

    @Test("A DAX connection on an exchange reaches an in-process cluster, which asks DynamoDB in its own requests")
    func inProcessItems() async throws {
        let books = DAXBooksEndpoint()
        let session = try await DynamoDBConnector(exchange: books.exchange).connect(profile: Self.daxProfile(),
                                                                                    secrets: ConnectionSecrets(awsSecretAccessKey: DynamoDBUnitTest.keys.secretAccessKey))
        #expect(session.usesDAX)
        let plane = session.dataPlane

        _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book,
                                                           options: DynamoDBWriteOptions(conditionExpression: "attribute_not_exists(Id)")))
        #expect(books.items.value["b1"] == Self.book)
        let put = try #require(books.lastBody("PutItem"))
        #expect(put["ConditionExpression"] as? String == "attribute_not_exists(#n0)")
        #expect(put["ExpressionAttributeNames"] as? NSDictionary == ["#n0": "Id"])

        let refused = await #expect(throws: DynamoDBError.self) {
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book,
                                                               options: DynamoDBWriteOptions(conditionExpression: "attribute_not_exists(Id)")))
        }
        #expect(refused?.code == "ConditionalCheckFailedException")
        #expect(refused?.isConditionFailure == true)

        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")])).item == Self.book)
        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("nope")])).item == nil)
        let projected = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")], projectionExpression: "Title, Tags[1], #i.Pages",
                                                                       expressionAttributeNames: ["#i": "Info"]))
        #expect(projected.item == ["Title": .string("Dune"), "Tags": .list([.string("classic")]), "Info": .map(["Pages": .number(DynamoDBNumber(412))])])
        // The cluster picks the projection out of the whole item.
        #expect(books.lastBody("GetItem")?["ProjectionExpression"] == nil)

        _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: ["Id": .string("b2"), "Title": .string("Emma")]))
        let first = try await plane.scan(DynamoDBScanRequest(tableName: "Books", options: DynamoDBReadOptions(limit: 1)))
        #expect(first.items == [Self.book])
        #expect(first.lastEvaluatedKey == ["Id": .string("b1")])
        #expect(books.lastBody("Scan")?["Limit"] as? Int == 1)
        let query = try await plane.query(DynamoDBQueryRequest(tableName: "Books", keyConditionExpression: "Id = :id",
                                                               options: DynamoDBReadOptions(projectionExpression: "Title",
                                                                                            expressionAttributes: DynamoDBExpressionAttributes(values: [":id": .string("b2")]))))
        #expect(query.items.map { $0["Title"] } == [.string("Dune"), .string("Emma")])
        #expect(query.items.allSatisfy { $0.names == ["Title"] })
        let queried = try #require(books.lastBody("Query"))
        #expect(queried["KeyConditionExpression"] as? String == "#n0 = :v0")
        #expect(queried["ExpressionAttributeValues"] as? NSDictionary == [":v0": ["S": "b2"]])

        let updated = try await plane.updateItem(DynamoDBUpdateItemRequest(
            tableName: "Books", key: ["Id": .string("b1")], updateExpression: "SET #y = #y + :one",
            options: DynamoDBWriteOptions(expressionAttributes: DynamoDBExpressionAttributes(names: ["#y": "Year"], values: [":one": .number(DynamoDBNumber(1))]),
                                          returnValues: .updatedNew, returnConsumedCapacity: .total)))
        #expect(updated.attributes == ["Year": .number(DynamoDBNumber(1966))])
        #expect(updated.consumedCapacity?.total.capacityUnits == 1)
        let update = try #require(books.lastBody("UpdateItem"))
        #expect(update["UpdateExpression"] as? String == "SET #n0 = #n0 + :v0")
        #expect(update["ReturnValues"] as? String == "UPDATED_NEW")

        let cancelled = await #expect(throws: DynamoDBError.self) {
            _ = try await plane.transactWriteItems(DynamoDBTransactWriteItemsRequest(transactItems: [
                .conditionCheck(tableName: "Books", key: ["Id": .string("b1")], conditionExpression: "attribute_not_exists(Id)", returnsItemOnConditionFailure: true),
                .delete(tableName: "Books", key: ["Id": .string("b2")]),
            ], clientRequestToken: "token-1"))
        }
        #expect(cancelled?.code == "TransactionCanceledException")
        #expect(cancelled?.cancellationReasons.map(\.code) == ["ConditionalCheckFailed", "None"])
        #expect(cancelled?.cancellationReasons.first?.item == ["Id": .string("b1"), "Title": .string("Dune")])
        let transaction = try #require(books.lastBody("TransactWriteItems"))
        #expect(transaction["ClientRequestToken"] as? String == "token-1")
        let actions = try #require(transaction["TransactItems"] as? [NSDictionary])
        #expect((actions.first?["ConditionCheck"] as? NSDictionary)?["ReturnValuesOnConditionCheckFailure"] as? String == "ALL_OLD")

        _ = try await plane.deleteItem(DynamoDBDeleteItemRequest(tableName: "Books", key: ["Id": .string("b2")]))
        #expect(books.items.value["b2"] == nil)

        let missing = await #expect(throws: DynamoDBError.self) {
            _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Gone", key: ["Id": .string("x")]))
        }
        #expect(missing?.code == "ResourceNotFoundException")
        await session.close()
    }

    // MARK: The server's side

    /// A server for the books endpoint, with one node.
    static func server(_ books: DAXBooksEndpoint, keys: [DAXServer.Keys]? = nil, now: @escaping @Sendable () -> Date = { Date() }) -> DAXServer {
        DAXServer(region: "us-east-1", nodes: DAXServer.madeUpNodes(clusterEndpoint: "local.dax", port: 8111, region: "us-east-1", count: 1),
                  backend: DynamoDBUnitTest.client(books.exchange), keys: keys, now: now)
    }

    /// Why the server refuses an authorization; nil when it takes it.
    static func refusal(_ server: DAXServer, accessKeyID: String, signature: String, stringToSign: String, sessionToken: String?) -> DAXServerError? {
        if case .failure(let error) = server.authorize(accessKeyID: accessKeyID, signature: signature, stringToSign: stringToSign, sessionToken: sessionToken) {
            return error
        }
        return nil
    }

    @Test("Signatures are checked against the keys given: the string signed, the region, the time and the secret")
    func authorization() async throws {
        let date = Date(timeIntervalSince1970: 1_796_601_600)
        let server = Self.server(DAXBooksEndpoint(), keys: [DAXServer.Keys(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret")], now: { date })
        let toSign = DAXAuthorization.stringToSign(region: "us-east-1", date: date)
        let signature = DAXAuthorization.signature(secretAccessKey: "secret", region: "us-east-1", date: date)
        #expect(Self.refusal(server, accessKeyID: "AKIDEXAMPLE", signature: signature, stringToSign: toSign, sessionToken: nil) == nil)
        // The host may be signed with its scheme, too.
        let withScheme = DAXAuthorization.stringToSign(region: "us-east-1", date: date, host: "https://dax.amazonaws.com")
        let schemeSignature = DAXAuthorization.signature(secretAccessKey: "secret", region: "us-east-1", date: date, host: "https://dax.amazonaws.com")
        #expect(Self.refusal(server, accessKeyID: "AKIDEXAMPLE", signature: schemeSignature, stringToSign: withScheme, sessionToken: nil) == nil)

        let wrongSecret = DAXAuthorization.signature(secretAccessKey: "other", region: "us-east-1", date: date)
        #expect(Self.refusal(server, accessKeyID: "AKIDEXAMPLE", signature: wrongSecret, stringToSign: toSign, sessionToken: nil)?.codes == [4, 23, 31, 32])
        #expect(Self.refusal(server, accessKeyID: "AKIDOTHER", signature: signature, stringToSign: toSign, sessionToken: nil)?.errorCode
            == "UnrecognizedClientException")
        let otherRegion = DAXAuthorization.stringToSign(region: "eu-west-1", date: date)
        #expect(Self.refusal(server, accessKeyID: "AKIDEXAMPLE", signature: signature, stringToSign: otherRegion, sessionToken: nil)?.codes == [4, 23, 31, 32])
        let stale = date.addingTimeInterval(-3600)
        #expect(Self.refusal(server, accessKeyID: "AKIDEXAMPLE", signature: DAXAuthorization.signature(secretAccessKey: "secret", region: "us-east-1", date: stale),
                               stringToSign: DAXAuthorization.stringToSign(region: "us-east-1", date: stale), sessionToken: nil)?.codes == [4, 23, 31, 34])
        #expect(DAXServer.amzDate("20261207T120000Z") == Date(timeIntervalSince1970: 1_796_644_800))
        #expect(DAXServer.amzDate("2026-12-07") == nil)
    }

    @Test("A data plane whose keys the server refuses says so in DynamoDB's words; good keys go through")
    func refusedKeys() async throws {
        let books = DAXBooksEndpoint()
        books.items.withLock { $0["b1"] = Self.book }
        let server = Self.server(books, keys: [DAXServer.Keys(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret")])
        func plane(_ credentials: DAXTestCredentials) async throws -> DAXDataPlane {
            let nodes = server.nodes
            let opener = DAXStreamOpener(replacement: { host, _ in DAXLoopbackStream(server: server, node: nodes.first { $0.address == host } ?? nodes[0]) })
            let settings = DAXNodeSettings(opener: opener, credentials: credentials, region: "us-east-1", connectTimeout: .seconds(5), requestTimeout: .seconds(5))
            let cluster = try await DAXCluster.discover(host: "local.dax", port: 8111, usesTLS: false, settings: settings)
            return DAXDataPlane(cluster: cluster, profile: DynamoDBProfile(deployment: .dax, region: "us-east-1", maxAttempts: 2), credentials: credentials,
                                region: "us-east-1", clusterEndpoint: "local.dax:8111", sleep: { _ in })
        }
        let good = try await plane(DAXTestCredentials())
        #expect(try await good.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")])).item == Self.book)
        await good.close()

        let refused = await #expect(throws: (any Error).self) {
            let bad = try await plane(DAXTestCredentials(keys: AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wrong")))
            defer { Task { await bad.close() } }
            _ = try await bad.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")]))
        }
        let code = (refused as? DynamoDBError)?.code ?? (refused as? DAXServerError)?.exceptionCode
        #expect(code == "InvalidSignatureException")
    }

    /// A data plane on `server`'s nodes, found through its first node, signing in with `credentials`.
    static func plane(_ server: DAXServer, _ credentials: DAXTestCredentials) async throws -> DAXDataPlane {
        let opener = DAXStreamOpener(replacement: { host, _ in
            let nodes = server.nodes
            return DAXLoopbackStream(server: server, node: nodes.first { $0.address == host } ?? nodes[0])
        })
        let settings = DAXNodeSettings(opener: opener, credentials: credentials, region: "us-east-1", connectTimeout: .seconds(5), requestTimeout: .seconds(5))
        let cluster = try await DAXCluster.discover(host: "local.dax", port: 8111, usesTLS: false, settings: settings)
        return DAXDataPlane(cluster: cluster, profile: DynamoDBProfile(deployment: .dax, region: "us-east-1", maxAttempts: 1), credentials: credentials,
                            region: "us-east-1", clusterEndpoint: "local.dax:8111", sleep: { _ in })
    }

    @Test("A server with a lookup hands each caller's items to the caller's own backend, wants a temporary key's session token, and refuses one whose time is up")
    func callers() async throws {
        let first = DAXBooksEndpoint()
        first.items.withLock { $0["b1"] = Self.book }
        let second = DAXBooksEndpoint()
        let made = LockedValue<[String]>([])
        let server = DAXServer(region: "us-east-1", nodes: DAXServer.madeUpNodes(clusterEndpoint: "local.dax", port: 8111, region: "us-east-1", count: 1),
                               keys: { id in
                                   switch id {
                                   case "AKIDFIRST": .known(DAXServer.Keys(accessKeyID: id, secretAccessKey: "one"))
                                   case "ASIATEMP": .known(DAXServer.Keys(accessKeyID: id, secretAccessKey: "two", sessionToken: "token"))
                                   case "ASIAOLD": .expired
                                   default: .unknown
                                   }
                               },
                               backend: { keys in
                                   made.withLock { $0.append(keys.accessKeyID) }
                                   return DynamoDBUnitTest.client((keys.accessKeyID == "AKIDFIRST" ? first : second).exchange)
                               })
        let key: DynamoDBItem = ["Id": .string("b1")]
        let firstPlane = try await Self.plane(server, DAXTestCredentials(keys: AWSCredentials(accessKeyID: "AKIDFIRST", secretAccessKey: "one")))
        #expect(try await firstPlane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key)).item == Self.book)
        await firstPlane.close()
        let temporary = try await Self.plane(server, DAXTestCredentials(keys: AWSCredentials(accessKeyID: "ASIATEMP", secretAccessKey: "two", sessionToken: "token")))
        #expect(try await temporary.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key)).item == nil)
        await temporary.close()
        #expect(made.value.contains("AKIDFIRST") && made.value.contains("ASIATEMP"))

        func code(_ credentials: AWSCredentials) async -> String? {
            let refused = await #expect(throws: (any Error).self) {
                let plane = try await Self.plane(server, DAXTestCredentials(keys: credentials))
                defer { Task { await plane.close() } }
                _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key))
            }
            return (refused as? DynamoDBError)?.code ?? (refused as? DAXServerError)?.exceptionCode
        }
        #expect(await code(AWSCredentials(accessKeyID: "ASIATEMP", secretAccessKey: "two")) == "UnrecognizedClientException")
        #expect(await code(AWSCredentials(accessKeyID: "ASIAOLD", secretAccessKey: "three", sessionToken: "old")) == "ExpiredTokenException")
        #expect(await code(AWSCredentials(accessKeyID: "AKIDNOBODY", secretAccessKey: "four")) == "UnrecognizedClientException")
    }

    @Test("A server with a node source lists the nodes it gives each time they're asked for, so finding them again shows a resize")
    func nodeSource() async throws {
        let count = LockedValue(1)
        let books = DAXBooksEndpoint()
        let server = DAXServer(region: "us-east-1", nodes: DAXServer.madeUpNodes(clusterEndpoint: "local.dax", port: 8111, region: "us-east-1", count: 1),
                               backend: DynamoDBUnitTest.client(books.exchange), nodeSource: {
                                   DAXServer.madeUpNodes(clusterEndpoint: "local.dax", port: 8111, region: "us-east-1", count: count.value)
                               })
        let plane = try await Self.plane(server, DAXTestCredentials())
        #expect(await plane.status().nodes.count == 1)
        count.set(4)
        await plane.refreshNodes()
        let grown = await plane.status().nodes
        #expect(grown.map(\.address) == ["10.0.1.11", "10.0.2.12", "10.0.3.13", "10.0.4.14"])
        #expect(server.nodes.count == 4)
        count.set(2)
        await plane.refreshNodes()
        #expect(await plane.status().nodes.count == 2)
        await plane.close()
    }

    @Test("The wire: a preamble and requests in any pieces, a wrong preamble or an unknown method ends the connection")
    func wire() async throws {
        let server = Self.server(DAXBooksEndpoint())
        let node = server.nodes[0]
        let replies = LockedValue<[UInt8]>([])
        let closed = LockedValue(false)
        let connection = server.connection(to: node, output: { bytes in replies.withLock { $0 += bytes } }, close: { closed.set(true) })
        let date = Date()
        var request = DAXProtocol.preamble(session: 7)
        request += DAXAuthorization.request(credentials: AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret"), region: "us-east-1", date: date)
        request += DAXProtocol.request(.endpoints, arguments: [])
        for byte in request { await connection.receive([byte]) }
        var reader = DAXCBORReader(replies.value)
        #expect(try reader.read() == .array([]))
        let endpoints = try DAXEndpoint.list(try reader.read())
        #expect(endpoints.map(\.address) == ["10.0.1.11"])
        #expect(endpoints.first?.role == .leader)
        #expect(reader.isAtEnd)
        #expect(!closed.value)

        // An unknown method: NotImplemented, then the connection ends.
        replies.set([])
        var unknown = DAXCBORWriter()
        unknown.int(DAXProtocol.service)
        unknown.int(12345)
        await connection.receive(unknown.bytes)
        var errorReader = DAXCBORReader(replies.value)
        #expect(try errorReader.read() == .array([.unsigned(4), .unsigned(37), .unsigned(38), .unsigned(44)]))
        #expect(closed.value)

        // Without authorizing, a request is refused; the connection stays.
        let quiet = LockedValue<[UInt8]>([])
        let second = server.connection(to: node, output: { bytes in quiet.withLock { $0 += bytes } }, close: {})
        await second.receive(DAXProtocol.preamble(session: 8) + DAXProtocol.request(.endpoints, arguments: []))
        var refusal = DAXCBORReader(quiet.value)
        #expect(try refusal.read() == .array([.unsigned(4), .unsigned(23), .unsigned(31), .unsigned(33)]))

        // A preamble that isn't DAX's.
        let wrongClosed = LockedValue(false)
        let third = server.connection(to: node, output: { _ in }, close: { wrongClosed.set(true) })
        var writer = DAXCBORWriter()
        writer.text("HTTP/1.1")
        writer.int(0)
        writer.null()
        writer.mapHeader(0)
        writer.int(0)
        await third.receive(writer.bytes)
        #expect(wrongClosed.value)
    }

    @Test("DynamoDB's errors go out as DAX's codes, and read back as the same exceptions")
    func errorCodes() {
        let cases: [(String, [Int])] = [
            ("ConditionalCheckFailedException", [4, 37, 38, 39, 43]), ("ResourceNotFoundException", [4, 37, 38, 39, 41]),
            ("ValidationException", [4, 37, 38, 39, 46]), ("ProvisionedThroughputExceededException", [4, 37, 38, 39, 40]),
            ("ThrottlingException", [4, 37, 38, 39, 50]), ("TransactionCanceledException", [4, 37, 38, 39, 58]),
            ("TransactionConflictException", [4, 37, 38, 39, 57]), ("InternalServerError", [3, 37, 54]), ("AccessDeniedException", [4, 37, 38, 42]),
        ]
        for (code, codes) in cases {
            let error = DAXServer.serverError(DynamoDBError(code: code, message: "m", status: 400))
            #expect(error.codes == codes, "\(code)")
            var reader = DAXCBORReader(DAXServer.encode(error))
            let read = DAXServerError(codes: (try? reader.read())?.array?.compactMap(\.int) ?? [], message: (try? reader.read()) ?? .null,
                                      details: (try? reader.read()) ?? .null)
            #expect(read.exceptionCode == code)
            #expect(read.message == "m")
        }
        #expect(DAXServer.serverError(DynamoDBError(code: "SomethingNew", message: "m")).codes == [4, 37, 38, 39, 46])
    }

    // MARK: The management API

    static func managementClient(_ exchange: DynamoDBScriptedExchange, readOnly: Bool = false) -> DynamoDBClient {
        DynamoDBUnitTest.client(exchange, profile: daxProfile(readOnly: readOnly))
    }

    static let clusterJSON = #"""
    {"ClusterName":"pugshop","Description":"Shop cache","ClusterArn":"arn:aws:dax:us-west-2:123456789012:cache/pugshop","TotalNodes":3,
     "ActiveNodes":2,"NodeType":"dax.r5.large","Status":"modifying",
     "ClusterDiscoveryEndpoint":{"Address":"pugshop.abc123.dax-clusters.us-west-2.amazonaws.com","Port":9111,
       "URL":"daxs://pugshop.abc123.dax-clusters.us-west-2.amazonaws.com"},
     "NodeIdsToRemove":[],
     "Nodes":[{"NodeId":"pugshop-a","Endpoint":{"Address":"pugshop-a.abc123.nodes.dax-clusters.us-west-2.amazonaws.com","Port":9111},
               "NodeCreateTime":1796601600,"AvailabilityZone":"us-west-2a","NodeStatus":"available","ParameterGroupStatus":"in-sync"},
              {"NodeId":"pugshop-b","AvailabilityZone":"us-west-2b","NodeStatus":"creating"}],
     "PreferredMaintenanceWindow":"sun:05:00-sun:06:00","NotificationConfiguration":{"TopicArn":"arn:aws:sns:us-west-2:123456789012:dax","TopicStatus":"active"},
     "SubnetGroup":"default","SecurityGroups":[{"SecurityGroupIdentifier":"sg-1","Status":"active"}],
     "IamRoleArn":"arn:aws:iam::123456789012:role/DAXAccess",
     "ParameterGroup":{"ParameterGroupName":"default.dax1.0","ParameterApplyStatus":"in-sync","NodeIdsToReboot":[]},
     "SSEDescription":{"Status":"ENABLED"},"ClusterEndpointEncryptionType":"TLS","NetworkType":"ipv4"}
    """#

    @Test("DescribeClusters: every page, each cluster's endpoint, nodes and settings, and the settings a connection takes")
    func describeClusters() async throws {
        let exchange = DynamoDBScriptedExchange([
            .json(#"{"Clusters":["# + Self.clusterJSON + #"],"NextToken":"t1"}"#),
            .json(#"{"Clusters":[{"ClusterName":"archive","Status":"available","ClusterEndpointEncryptionType":"NONE","#
                + #""ClusterDiscoveryEndpoint":{"Address":"archive.abc123.dax-clusters.us-west-2.amazonaws.com","Port":8111}}]}"#),
        ])
        let clusters = try await DAXManagement.clusters(Self.managementClient(exchange))
        #expect(clusters.map(\.name) == ["archive", "pugshop"])
        let requests = exchange.requests
        #expect(requests.map(\.target) == ["AmazonDAXV3.DescribeClusters", "AmazonDAXV3.DescribeClusters"])
        #expect(requests.first?.headers["host"] == "dax.us-west-2.amazonaws.com")
        #expect(requests.first?.headers["content-type"] == "application/x-amz-json-1.1")
        #expect(requests.first?.headers["authorization"]?.contains("/us-west-2/dax/aws4_request") == true)
        #expect(DynamoDBUnitTest.object(requests[0].body) == ["MaxResults": 100])
        #expect(DynamoDBUnitTest.object(requests[1].body) == ["MaxResults": 100, "NextToken": "t1"])

        let shop = clusters[1]
        #expect(shop.totalNodes == 3)
        #expect(shop.activeNodes == 2)
        #expect(shop.status == "modifying")
        #expect(!shop.isAvailable)
        #expect(shop.nodes.map(\.nodeID) == ["pugshop-a", "pugshop-b"])
        #expect(shop.nodes.first?.endpoint?.port == 9111)
        #expect(shop.nodes.first?.createdAt == Date(timeIntervalSince1970: 1_796_601_600))
        #expect(shop.nodes.last?.endpoint == nil)
        #expect(shop.securityGroups == [DAXClusterDescription.SecurityGroup(id: "sg-1", status: "active")])
        #expect(shop.parameterGroup == "default.dax1.0")
        #expect(shop.encryptionAtRest == "ENABLED")
        #expect(shop.notificationTopicStatus == "active")
        #expect(shop.usesTLS)
        #expect(shop.connectionSettings == DynamoDBDAXSettings(clusterEndpoint: "daxs://pugshop.abc123.dax-clusters.us-west-2.amazonaws.com", usesTLS: true,
                                                               clusterName: "pugshop"))
        #expect(clusters[0].connectionSettings == DynamoDBDAXSettings(clusterEndpoint: "dax://archive.abc123.dax-clusters.us-west-2.amazonaws.com:8111",
                                                                      usesTLS: false, clusterName: "archive"))
        #expect(clusters[0].connectionSettings?.endpoint?.port == 8111)
        #expect(DAXClusterDescription(name: "new").connectionSettings == nil)

        let one = DynamoDBScriptedExchange([.json(#"{"Clusters":["# + Self.clusterJSON + "]}")])
        #expect(try await DAXManagement.cluster(named: "pugshop", client: Self.managementClient(one)).name == "pugshop")
        #expect(DynamoDBUnitTest.object(one.requests[0].body) == ["ClusterNames": ["pugshop"]])

        let missing = DynamoDBScriptedExchange([.error("ClusterNotFoundFault", "Cluster nope not found.")])
        let error = await #expect(throws: DynamoDBError.self) { _ = try await DAXManagement.cluster(named: "nope", client: Self.managementClient(missing)) }
        #expect(error?.code == "ClusterNotFoundFault")
        #expect(error?.service == .daxManagement)
    }

    @Test("Parameters, subnet groups, events and tags read; TTLs read as durations")
    func parametersEventsAndTags() async throws {
        let parameters = DynamoDBScriptedExchange([.json(#"""
        {"Parameters":[{"ParameterName":"record-ttl-millis","ParameterValue":"300000","Description":"Item cache TTL","Source":"user","DataType":"integer",
          "IsModifiable":"TRUE","ChangeType":"IMMEDIATE"},
          {"ParameterName":"query-ttl-millis","ParameterType":"NODE_TYPE_SPECIFIC","NodeTypeSpecificValues":[{"NodeType":"dax.r5.large","Value":"0"}]}]}
        """#)])
        let read = try await DAXManagement.parameters(group: "default.dax1.0", client: Self.managementClient(parameters))
        #expect(read.map(\.name) == ["query-ttl-millis", "record-ttl-millis"])
        #expect(read[1].value == "300000")
        #expect(read[0].value == "dax.r5.large: 0")
        #expect(DynamoDBUnitTest.object(parameters.requests[0].body) == ["ParameterGroupName": "default.dax1.0", "MaxResults": 100])
        #expect(DAXClusterParameter.durationText(milliseconds: "300000") == "5 minutes")
        #expect(DAXClusterParameter.durationText(milliseconds: "60000") == "1 minute")
        #expect(DAXClusterParameter.durationText(milliseconds: "0") == "0 (nothing is cached)")
        #expect(DAXClusterParameter.durationText(milliseconds: "1500") == "1500 ms")
        #expect(DAXClusterParameter.durationText(milliseconds: "7200000") == "2 hours")

        let subnets = DynamoDBScriptedExchange([.json(#"""
        {"SubnetGroups":[{"SubnetGroupName":"default","Description":"Default","VpcId":"vpc-1",
          "Subnets":[{"SubnetIdentifier":"subnet-a","SubnetAvailabilityZone":"us-west-2a"}]}]}
        """#)])
        let groups = try await Self.managementClient(subnets).send(DAXDescribeSubnetGroupsRequest(subnetGroupNames: ["default"]))
        #expect(groups == [DAXSubnetGroup(name: "default", description: "Default", vpcID: "vpc-1",
                                          subnets: [DAXSubnetGroup.Subnet(id: "subnet-a", availabilityZone: "us-west-2a")])])

        let events = DynamoDBScriptedExchange([.json(#"""
        {"Events":[{"SourceName":"pugshop","SourceType":"CLUSTER","Message":"Node added","Date":1796601600},
                   {"SourceName":"pugshop","SourceType":"CLUSTER","Message":"Cluster created","Date":1796500000}]}
        """#)])
        let listed = try await DAXManagement.events(cluster: "pugshop", days: 2, client: Self.managementClient(events))
        #expect(listed.map(\.message) == ["Node added", "Cluster created"])
        #expect(DynamoDBUnitTest.object(events.requests[0].body) == ["SourceName": "pugshop", "SourceType": "CLUSTER", "Duration": 2880, "MaxResults": 100])

        let tags = DynamoDBScriptedExchange([.json(#"{"Tags":[{"Key":"team","Value":"shop"}]}"#)])
        let arn = "arn:aws:dax:us-west-2:123456789012:cache/pugshop"
        #expect(try await DAXManagement.tags(arn: arn, client: Self.managementClient(tags)) == [DAXTagPage.Tag(key: "team", value: "shop")])
        #expect(DynamoDBUnitTest.object(tags.requests[0].body) == ["ResourceName": arn])
    }

    @Test("Adding, removing and restarting nodes: their requests, the cluster they answer with, and refused on a read-only connection")
    func changes() async throws {
        let exchange = DynamoDBScriptedExchange([.json(#"{"Cluster":"# + Self.clusterJSON + "}")])
        let client = Self.managementClient(exchange)
        let grown = try await client.send(DAXIncreaseReplicationFactorRequest(clusterName: "pugshop", newReplicationFactor: 3, availabilityZones: ["us-west-2c"]))
        #expect(grown.name == "pugshop")
        _ = try await client.send(DAXDecreaseReplicationFactorRequest(clusterName: "pugshop", newReplicationFactor: 2, nodeIDsToRemove: ["pugshop-c"]))
        _ = try await client.send(DAXRebootNodeRequest(clusterName: "pugshop", nodeID: "pugshop-a"))
        let bodies = exchange.requests.map { DynamoDBUnitTest.object($0.body) }
        #expect(exchange.requests.map(\.operation) == ["IncreaseReplicationFactor", "DecreaseReplicationFactor", "RebootNode"])
        #expect(bodies[0] == ["ClusterName": "pugshop", "NewReplicationFactor": 3, "AvailabilityZones": ["us-west-2c"]])
        #expect(bodies[1] == ["ClusterName": "pugshop", "NewReplicationFactor": 2, "NodeIdsToRemove": ["pugshop-c"]])
        #expect(bodies[2] == ["ClusterName": "pugshop", "NodeId": "pugshop-a"])

        let readOnly = DynamoDBScriptedExchange([.json("{}")])
        let refused = await #expect(throws: DynamoDBError.self) {
            _ = try await Self.managementClient(readOnly, readOnly: true).send(DAXRebootNodeRequest(clusterName: "pugshop", nodeID: "pugshop-a"))
        }
        #expect(refused?.code == DynamoDBError.ownPrefix + "ReadOnly")
        #expect(readOnly.requests.isEmpty)

        let empty = DynamoDBScriptedExchange([.json("{}")])
        await #expect(throws: DynamoDBError.self) { _ = try await Self.managementClient(empty).send(DAXRebootNodeRequest(clusterName: "pugshop", nodeID: "x")) }
    }
}
