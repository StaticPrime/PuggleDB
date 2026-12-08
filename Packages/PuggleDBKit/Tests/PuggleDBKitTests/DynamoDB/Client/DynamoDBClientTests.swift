import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB client")
struct DynamoDBClientTests {
    private let key: DynamoDBItem = ["pk": "p-1"]

    private func get() -> DynamoDBGetItemRequest {
        DynamoDBGetItemRequest(tableName: "orders", key: key)
    }

    private func put() -> DynamoDBPutItemRequest {
        DynamoDBPutItemRequest(tableName: "orders", item: ["pk": "p-1", "n": .number(DynamoDBNumber(3))])
    }

    @Test("Each request is POST / in JSON 1.0 with its target, asks for an unencoded reply, and is signed for the host and region it goes to with the headers DynamoDB checks: catches a signature for a host that wasn't sent")
    func signedRequest() async throws {
        let exchange = DynamoDBScriptedExchange([.checked(#"{"Item":{"pk":{"S":"p-1"}}}"#)])
        let reply = try await DynamoDBUnitTest.client(exchange).getItem(get())
        #expect(reply.item == key)
        let request = try #require(exchange.requests.first)
        #expect(request.url.absoluteString == "http://localhost:8000")
        #expect(request.target == "DynamoDB_20120810.GetItem")
        #expect(request.headers["content-type"] == "application/x-amz-json-1.0")
        #expect(request.headers["x-amz-target"] == "DynamoDB_20120810.GetItem")
        #expect(request.headers["accept-encoding"] == "identity")
        #expect(request.headers["host"] == "localhost:8000")
        #expect(request.headers["x-amz-date"] == "20261207T000000Z")
        #expect(request.headers["x-amz-security-token"] == nil)
        let authorization = try #require(request.headers["authorization"])
        #expect(authorization.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIAPUGGLEDBDDB00001/20261207/us-east-1/dynamodb/aws4_request, "
            + "SignedHeaders=accept-encoding;content-type;host;x-amz-date;x-amz-target, Signature="))
        let headers: [(name: String, value: String)] = ["accept-encoding", "content-type", "host", "x-amz-date", "x-amz-target"].map { ($0, request.headers[$0] ?? "") }
        let expected = AWSRequestSignature.authorization(method: "POST", headers: headers, body: request.body, credentials: DynamoDBUnitTest.keys,
                                                         region: "us-east-1", service: "dynamodb", date: Date(timeIntervalSince1970: 1_796_601_600))
        #expect(authorization == expected)
        #expect(request.bodyText == #"{"TableName":"orders","Key":{"pk":{"S":"p-1"}}}"#)
    }

    @Test("Temporary keys send their session token, signed")
    func sessionToken() async throws {
        let exchange = DynamoDBScriptedExchange([.checked("{}")])
        let keys = DynamoDBCountingKeys(AWSCredentials(accessKeyID: "ASIAPUGGLEDBDDB00002", secretAccessKey: "secret", sessionToken: "to/ken+="))
        _ = try await DynamoDBUnitTest.client(exchange, credentials: keys).getItem(get())
        let request = try #require(exchange.requests.first)
        #expect(request.headers["x-amz-security-token"] == "to/ken+=")
        #expect(request.headers["authorization"]?.contains("SignedHeaders=accept-encoding;content-type;host;x-amz-date;x-amz-security-token;x-amz-target") == true)
    }

    @Test("Throttling is tried again after growing waits until it goes through; a write too, since DynamoDB didn't act on it: catches a throttled write failed at once or tried without a wait")
    func throttlingRetried() async throws {
        let throttled = DynamoDBExchangeReply.error("ProvisionedThroughputExceededException", "The level of configured provisioned throughput for the table was exceeded.")
        let exchange = DynamoDBScriptedExchange([throttled, throttled, .checked("{}")])
        let waits = LockedValue<[Duration]>([])
        _ = try await DynamoDBUnitTest.client(exchange, waits: waits).putItem(put())
        #expect(exchange.operations == ["PutItem", "PutItem", "PutItem"])
        #expect(waits.value.count == 2)
        #expect(waits.value.allSatisfy { $0 <= .seconds(2) })
        let policy = DynamoDBRetryPolicy()
        #expect(policy.delay(afterAttempt: 1, throttled: true, random: 1) == .seconds(1))
        #expect(policy.delay(afterAttempt: 3, throttled: true, random: 1) == .seconds(4))
        #expect(policy.delay(afterAttempt: 2, throttled: false, random: 1) == .milliseconds(50))
        #expect(policy.delay(afterAttempt: 10, throttled: true, random: 1) == .seconds(20))
        #expect(policy.delay(afterAttempt: 3, throttled: true, random: 0) == .zero)
    }

    @Test("After the profile's tries throttling stops with its reasons; refusals that a retry can't change come back at once: catches a failed condition sent four times")
    func retriesEnd() async throws {
        let throttled = DynamoDBExchangeReply.error("ThrottlingException", "Throughput exceeds the current capacity of your table.",
                                                    extra: #""ThrottlingReasons":[{"reason":"TableWriteProvisionedThroughputExceeded","resource":"arn:aws:dynamodb:us-east-1:123456789012:table/orders"}]"#)
        let exchange = DynamoDBScriptedExchange([throttled])
        await #expect {
            _ = try await DynamoDBUnitTest.client(exchange).putItem(put())
        } throws: { error in
            guard let error = error as? DynamoDBError else { return false }
            return error.code == "ThrottlingException" && error.throttlingReasons.map(\.reason) == ["TableWriteProvisionedThroughputExceeded"]
                && error.localizedDescription.contains("TableWriteProvisionedThroughputExceeded")
        }
        #expect(exchange.operations.count == 4)

        for code in ["ConditionalCheckFailedException", "ValidationException", "TransactionCanceledException", "AccessDeniedException",
                     "ResourceNotFoundException"] {
            let refusal = DynamoDBScriptedExchange([.error(code, "No.")])
            await #expect(throws: DynamoDBError.self) { _ = try await DynamoDBUnitTest.client(refusal).putItem(put()) }
            #expect(refusal.operations.count == 1, "\(code)")
        }
    }

    @Test("A LimitExceededException about the table's own limits (\"Subscriber limit exceeded: Only 1 online index…\") comes back at once in DynamoDB's words, while one about operations at once is tried again: catches a second index's refusal sent four times with throttling's waits and wording")
    func tableLimits() async throws {
        let index = DynamoDBExchangeReply.error("LimitExceededException",
                                                "Subscriber limit exceeded: Only 1 online index can be created or deleted simultaneously per table")
        let updated = DynamoDBExchangeReply.checked(#"{"TableDescription":{"TableName":"orders","TableStatus":"UPDATING","KeySchema":[{"AttributeName":"id","KeyType":"HASH"}]}}"#)
        let refused = DynamoDBScriptedExchange([index, updated])
        let waits = LockedValue<[Duration]>([])
        let request = DynamoDBUpdateTableRequest(tableName: "orders", change: .deleteIndex("by-total"))
        do {
            _ = try await DynamoDBUnitTest.client(refused, waits: waits).send(request)
            Issue.record("The second index's refusal went through.")
        } catch let error as DynamoDBError {
            #expect(error.isTableLimit && !error.isThrottling && !error.isRetryable)
            #expect(error.localizedDescription == "Amazon DynamoDB refused the request: Subscriber limit exceeded: Only 1 online index can be created "
                + "or deleted simultaneously per table.")
        }
        #expect(refused.operations == ["UpdateTable"])
        #expect(waits.value.isEmpty)

        let busy = DynamoDBExchangeReply.error("LimitExceededException", "Too many operations for this subscriber, please try again later.")
        let retried = DynamoDBScriptedExchange([busy, updated])
        _ = try await DynamoDBUnitTest.client(retried).send(request)
        #expect(retried.operations == ["UpdateTable", "UpdateTable"])
    }

    @Test("A PartiQL INSERT of a key that's taken reads as such whether AWS (DuplicateItemException) or DynamoDB local (DuplicateItem) answers: catches DynamoDB local's code falling to the general wording")
    func duplicateItem() {
        for code in ["DuplicateItemException", "DuplicateItem"] {
            let error = DynamoDBError(code: code, message: "Duplicate primary key exists in table", status: 400, operation: "ExecuteStatement")
            #expect(error.localizedDescription == "An item with that key already exists (AWS said: “Duplicate primary key exists in table”).", "\(code)")
        }
    }

    @Test("A fault on AWS's side is tried again for reads and idempotent writes, never for a write that may have been applied: catches a PutItem sent twice after a 500")
    func serverFaults() async throws {
        let fault = DynamoDBExchangeReply.error("InternalServerError", "Internal server error", status: 500)
        let read = DynamoDBScriptedExchange([fault, .checked("{}")])
        _ = try await DynamoDBUnitTest.client(read).getItem(get())
        #expect(read.operations.count == 2)

        let write = DynamoDBScriptedExchange([fault, .checked("{}")])
        await #expect(throws: DynamoDBError.self) { _ = try await DynamoDBUnitTest.client(write).putItem(put()) }
        #expect(write.operations.count == 1)

        let transaction = DynamoDBScriptedExchange([fault, .checked("{}")])
        let request = DynamoDBTransactWriteItemsRequest(transactItems: [.put(tableName: "orders", item: ["pk": "p-2"])], clientRequestToken: "token-1")
        _ = try await DynamoDBUnitTest.client(transaction).transactWriteItems(request)
        #expect(transaction.operations.count == 2)
        #expect(Set(transaction.requests.map { DynamoDBUnitTest.object($0.body)?["ClientRequestToken"] as? String }) == ["token-1"])

        let batch = DynamoDBScriptedExchange([fault, .checked(#"{"UnprocessedItems":{}}"#)])
        _ = try await DynamoDBUnitTest.client(batch).batchWriteItem(DynamoDBBatchWriteItemRequest(requestItems: ["orders": [.put(item: ["pk": "p-3"])]]))
        #expect(batch.operations.count == 2)
    }

    @Test("A reply whose x-amz-crc32 doesn't match its body is tried again, and after the last try says it was damaged; a reply without one is taken: catches a truncated reply read as the answer")
    func checksums() async throws {
        let good = DynamoDBExchangeReply.checked(#"{"Item":{"pk":{"S":"p-1"}}}"#)
        let bad = DynamoDBExchangeReply.checked(#"{"Item":{"pk":{"S":"p-1"}}}"#, crc: "12345")
        let once = DynamoDBScriptedExchange([bad, good])
        #expect(try await DynamoDBUnitTest.client(once).getItem(get()).item == key)
        #expect(once.operations.count == 2)

        let always = DynamoDBScriptedExchange([bad])
        await #expect {
            _ = try await DynamoDBUnitTest.client(always).getItem(get())
        } throws: { error in
            (error as? DynamoDBError)?.code == "PuggleDB.DamagedReply"
        }
        #expect(always.operations.count == 4)

        let unchecked = DynamoDBScriptedExchange([.json(#"{"Item":{"pk":{"S":"p-1"}}}"#)])
        #expect(try await DynamoDBUnitTest.client(unchecked).getItem(get()).item == key)
        #expect(DynamoDBClient.checksumMatches(DynamoDBTransport.Reply(status: 200, headers: ["x-amz-crc32": "2745614147"], body: Data("{}".utf8))))
    }

    @Test("Keys AWS refuses are asked for again once, then the refusal comes back with advice: catches expired keys tried four times or never fetched again")
    func refusedKeys() async throws {
        let unknown = DynamoDBExchangeReply.error("UnrecognizedClientException", "The security token included in the request is invalid.")
        let keys = DynamoDBCountingKeys()
        let exchange = DynamoDBScriptedExchange([unknown])
        await #expect {
            _ = try await DynamoDBUnitTest.client(exchange, credentials: keys).getItem(get())
        } throws: { error in
            guard let error = error as? DynamoDBError else { return false }
            return error.isCredentialFailure && error.localizedDescription.contains("doesn’t recognize the access key ID")
        }
        #expect(keys.refusedCount == 1)
        #expect(exchange.operations.count == 2)

        let recovered = DynamoDBScriptedExchange([unknown, .checked("{}")])
        _ = try await DynamoDBUnitTest.client(recovered, credentials: DynamoDBCountingKeys()).getItem(get())
        #expect(recovered.operations.count == 2)
    }

    @Test("A read-only connection refuses writes before sending them and still reads: catches a PutItem sent on a read-only connection")
    func readOnly() async throws {
        let exchange = DynamoDBScriptedExchange([.checked("{}")])
        let client = DynamoDBUnitTest.client(exchange, profile: DynamoDBUnitTest.localProfile(isReadOnly: true))
        await #expect {
            _ = try await client.putItem(put())
        } throws: { error in
            (error as? DynamoDBError)?.code == "PuggleDB.ReadOnly"
        }
        await #expect(throws: DynamoDBError.self) {
            _ = try await client.send(DynamoDBExecuteStatementRequest(statement: "DELETE FROM orders WHERE pk = 'p-1'"))
        }
        #expect(exchange.operations.isEmpty)
        _ = try await client.getItem(get())
        _ = try await client.send(DynamoDBExecuteStatementRequest(statement: "SELECT * FROM orders"))
        #expect(exchange.operations == ["GetItem", "ExecuteStatement"])
    }

    @Test("A cancelled transaction's reasons, one per action, and a failed condition's item come with the error, in sentences that name the actions: catches the reasons dropped with the body")
    func errorDetails() async throws {
        let cancelled = DynamoDBExchangeReply.error("TransactionCanceledException", "Transaction cancelled, please refer cancellation reasons for specific reasons [None, ConditionalCheckFailed]",
                                                    extra: #""CancellationReasons":[{"Code":"None"},{"Code":"ConditionalCheckFailed","Message":"The conditional request failed","Item":{"pk":{"S":"p-2"},"n":{"N":"7"}}}]"#)
        let exchange = DynamoDBScriptedExchange([cancelled])
        let request = DynamoDBTransactWriteItemsRequest(transactItems: [.put(tableName: "orders", item: ["pk": "p-1"]),
                                                                        .conditionCheck(tableName: "orders", key: ["pk": "p-2"], conditionExpression: "attribute_not_exists(pk)")])
        do {
            _ = try await DynamoDBUnitTest.client(exchange).transactWriteItems(request)
            Issue.record("The transaction went through.")
        } catch let error as DynamoDBError {
            #expect(error.cancellationReasons.map(\.code) == ["None", "ConditionalCheckFailed"])
            #expect(error.cancellationReasons[1].item == ["pk": "p-2", "n": .number(DynamoDBNumber(7))])
            #expect(error.localizedDescription == "DynamoDB cancelled the transaction, so none of its changes were made: action 2 failed its condition: "
                + "The conditional request failed.")
            #expect(error.requestID == nil)
            #expect(error.status == 400)
            #expect(error.body != nil)
        }

        let failed = DynamoDBScriptedExchange([.error("ConditionalCheckFailedException", "The conditional request failed",
                                                     extra: #""Item":{"pk":{"S":"p-1"},"n":{"N":"2"}}"#)])
        do {
            _ = try await DynamoDBUnitTest.client(failed).putItem(put())
            Issue.record("The put went through.")
        } catch let error as DynamoDBError {
            #expect(error.isConditionFailure)
            #expect(error.item == ["pk": "p-1", "n": .number(DynamoDBNumber(2))])
            #expect(error.localizedDescription == "The condition wasn’t met, so DynamoDB changed nothing (AWS said: “The conditional request failed”).")
        }
    }

    @Test("Error codes are read from __type with its namespace left out, from the header when the body has none, and from the status last; the request ID from its header")
    func errorCodes() {
        func error(_ body: String, status: Int = 400, headers: [String: String] = [:]) -> DynamoDBError {
            DynamoDBError(status: status, headers: headers, body: Data(body.utf8), service: .dynamoDB, operation: "GetItem", region: "us-east-1")
        }
        #expect(error(#"{"__type":"com.amazon.coral.validate#ValidationException","Message":"One or more parameter values were invalid"}"#).code
            == "ValidationException")
        #expect(error(#"{"__type":"com.amazon.coral.validate#ValidationException","Message":"Bad"}"#).message == "Bad")
        #expect(error("", status: 413, headers: ["x-amzn-errortype": "RequestEntityTooLarge:http://internal.amazon.com/coral/com.amazon.coral.service/"]).code
            == "RequestEntityTooLarge")
        #expect(error("<html>", status: 503).code == "ServiceUnavailable")
        #expect(error("", status: 503).isRetryable)
        #expect(error("{}", headers: ["x-amzn-requestid": "ABC123"]).requestID == "ABC123")
        #expect(error(#"{"__type":"com.amazonaws.dynamodb.v20120810#TransactionConflictException","message":"x"}"#).isRetryable)
        #expect(!error(#"{"__type":"com.amazonaws.dynamodb.v20120810#ItemCollectionSizeLimitExceededException","message":"x"}"#).isRetryable)
    }

    @Test("An endpoint out of reach fails at once with where it was; a dropped connection is tried again for a read only: catches a write sent again after its connection dropped")
    func unreachable() async throws {
        let refused = DynamoDBTransport.Unreachable(description: "Could not connect to the server.", host: "localhost", isTransient: false)
        let down = DynamoDBScriptedExchange(script: [.failure(refused)])
        await #expect {
            _ = try await DynamoDBUnitTest.client(down).getItem(get())
        } throws: { error in
            guard let error = error as? DynamoDBError else { return false }
            return error.code == "PuggleDB.Unreachable" && error.localizedDescription == "PuggleDB couldn’t reach Amazon DynamoDB at localhost: Could not connect to the server."
        }
        #expect(down.operations.count == 1)

        let dropped = DynamoDBTransport.Unreachable(description: "The network connection was lost.", host: "localhost", isTransient: true)
        let read = DynamoDBScriptedExchange(script: [.failure(dropped), .success(.checked("{}"))])
        _ = try await DynamoDBUnitTest.client(read).getItem(get())
        #expect(read.operations.count == 2)
        let write = DynamoDBScriptedExchange(script: [.failure(dropped), .success(.checked("{}"))])
        await #expect(throws: DynamoDBError.self) { _ = try await DynamoDBUnitTest.client(write).putItem(put()) }
        #expect(write.operations.count == 1)
    }

    @Test("Cancelling the task stops the retries: catches a cancelled request still tried after its wait")
    func cancellation() async throws {
        let throttled = DynamoDBExchangeReply.error("ThrottlingException", "Slow down.")
        let exchange = DynamoDBScriptedExchange([throttled])
        var client = DynamoDBUnitTest.client(exchange)
        client.sleep = { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { _ = try await client.getItem(DynamoDBGetItemRequest(tableName: "orders", key: ["pk": "p-1"])) }
        #expect(exchange.operations.count == 1)
        let task = Task { try await DynamoDBUnitTest.client(exchange).getItem(DynamoDBGetItemRequest(tableName: "orders", key: ["pk": "p-1"])) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("Over HTTP to a JSON 1.0 endpoint that checks signatures for the host it receives: the request is signed for 127.0.0.1 and its port, the reply's checksum checked: catches a signature AWS would refuse at a VPC endpoint")
    func overHTTP() async throws {
        let keys = DynamoDBUnitTest.keys
        let endpoint = try await ScriptedAWSEndpoint.start(credentials: [keys], checksSentHost: true) { call in
            call.target == "DynamoDB_20120810.ListTables" ? AWSReplies.json10(#"{"TableNames":["orders","pets"]}"#)
                : AWSReplies.json10Error("ValidationException", "Unexpected call")
        }
        defer { endpoint.stop() }
        let profile = DynamoDBProfile(deployment: .customEndpoint, region: "us-west-2", endpointURL: endpoint.url.absoluteString,
                                      aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: keys.accessKeyID)))
        let transport = try await DynamoDBTransport.open(profile: profile, secrets: ConnectionSecrets(), sshHostKeys: nil)
        defer { transport.close() }
        let client = DynamoDBClient(profile: profile, credentials: AWSStaticCredentialsProvider(keys), transport: transport)
        let reply = try await client.send(DynamoDBListTablesRequest())
        #expect(reply.tableNames == ["orders", "pets"])
        let call = try #require(endpoint.calls.first)
        #expect(call.signatureMatches)
        #expect(call.service == "dynamodb" && call.region == "us-west-2")
        #expect(call.headers["content-type"] == "application/x-amz-json-1.0")
        #expect(call.headers["accept-encoding"] == "identity")
        #expect(call.headers["host"] == "127.0.0.1:\(endpoint.url.port ?? 0)")

        let wrongKeys = DynamoDBClient(profile: profile, credentials: AWSStaticCredentialsProvider(AWSCredentials(accessKeyID: keys.accessKeyID,
                                                                                                                  secretAccessKey: "wrong")),
                                       transport: transport)
        await #expect {
            _ = try await wrongKeys.send(DynamoDBListTablesRequest())
        } throws: { error in
            (error as? DynamoDBError)?.code == "InvalidSignatureException"
        }
    }
}
