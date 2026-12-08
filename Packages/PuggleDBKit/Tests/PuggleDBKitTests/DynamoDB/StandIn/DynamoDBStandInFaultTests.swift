@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Fault rules and capacity enforcement, against a fake DynamoDB local: what each action sends, which requests a rule
/// takes, and when a provisioned or on-demand table is throttled.
@Suite("DynamoDB stand-in faults and capacity")
struct DynamoDBStandInFaultTests {
    typealias Support = DynamoDBStandInTestSupport
    typealias Rule = DynamoDBStandInFaultRule

    /// Sends `METHOD /_puggledb/<name>` with the stand-in's token and `body`.
    static func control(_ standIn: DynamoDBStandIn, _ method: String, _ name: String, body: String? = nil) async throws -> Support.Reply {
        let base = try #require(standIn.summary.controlURL)
        var request = URLRequest(url: try #require(URL(string: base + "/" + name)), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue(standIn.front.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
        request.httpBody = body.map { Data($0.utf8) }
        return try await Support.transfer(request)
    }

    static func faults(_ standIn: DynamoDBStandIn) -> [(id: String, action: String)] {
        standIn.events.recorded.filter { $0.name == "fault" }.map { ($0.text("id") ?? "", $0.text("action") ?? "") }
    }

    // MARK: Rules

    @Test("Fault rules are read from a list, {\"rules\": [...]}, or one rule, with their defaults; a rule that can't be used is refused with a sentence naming it and what's wrong: catches a rules file that's taken half-read")
    func reading() throws {
        let one = try Rule.rules(from: Data(#"{"action":"drop"}"#.utf8))
        #expect(one == [Rule(id: "fault-1", action: .drop)])
        let listed = try Rule.rules(from: Data("""
            {"rules":[{"id":"t1","match":{"service":"dynamodb","operation":["Query","Scan"],"table":"Music","index":null},"after":2,"count":3,
             "probability":0.5,"action":"throttle","code":"ThrottlingException","reason":"TableReadKeyRangeThroughputExceeded"},
             {"action":"delay","ms":250},{"action":"error","code":"ServiceUnavailable","status":503,"message":"Try later."}]}
            """.utf8))
        #expect(listed.count == 3)
        #expect(listed[0] == Rule(id: "t1", match: Rule.Match(services: ["dynamodb"], operations: ["Query", "Scan"], tables: ["Music"]), after: 2, count: 3,
                                  probability: 0.5, action: .throttle, code: "ThrottlingException", reason: "TableReadKeyRangeThroughputExceeded"))
        #expect(listed[1].id == "fault-2" && listed[1].milliseconds == 250)
        #expect(listed[2].status == 503 && listed[2].message == "Try later.")
        #expect(try Rule.rules(from: Data("[]".utf8)).isEmpty)

        let refusals: [(String, String)] = [
            ("not json", "The fault rules aren't JSON."),
            (#"{"id":"x"}"#, "The fault rules are a list of rules"),
            (#"[{"id":"x","action":"explode"}]"#, "Fault rule “x”: “explode” isn't an action"),
            (#"[{"id":"x","action":"drop","probability":2}]"#, "Fault rule “x”: “probability” is from 0 to 1."),
            (#"[{"id":"x","action":"drop","count":-1}]"#, "Fault rule “x”: “count” is a whole number"),
            (#"[{"id":"x","action":"drop","match":{"table":3}}]"#, "Fault rule “x”: “match.table” is a text or a list of texts."),
            (#"[{"id":"x","action":"throttle","code":"SlowDown"}]"#, "Fault rule “x”: a throttle's “code” is one of"),
            (#"[{"id":"x","action":"error","status":99}]"#, "Fault rule “x”: “status” is an HTTP status"),
            (#"[{"id":"x","action":"drop"},{"id":"x","action":"reset"}]"#, "Two fault rules have the ID “x”."),
            (#"[{"action":"drop"},3]"#, "Fault rule 2 isn't an object."),
        ]
        for (text, words) in refusals {
            do {
                _ = try Rule.rules(from: Data(text.utf8))
                Issue.record("“\(text)” was taken")
            } catch {
                #expect(error.description.hasPrefix(words), "\(text): \(error.description)")
            }
        }
    }

    @Test("A rule matches on service, operation, table, index, region and account, skips its first `after` matches, acts at most `count` times, and draws its probability from the seeded generator, so the same seed acts the same way; the first rule that acts decides, and one that doesn't lets the next decide: catches rules that act on the wrong requests or can't be repeated")
    func deciding() {
        let faults = DynamoDBStandInFaults(seed: 7)
        faults.replace([
            Rule(id: "music", match: Rule.Match(tables: ["Music"], regions: ["us-east-1"]), after: 1, count: 2, action: .throttle),
            Rule(id: "streams", match: Rule.Match(services: ["streams"]), action: .error),
            Rule(id: "index", match: Rule.Match(operations: ["Query"], indexes: ["ByArtist"]), action: .delay),
            Rule(id: "other", match: Rule.Match(accounts: ["210987654321"]), action: .drop),
        ])
        func decide(_ operation: String = "GetItem", tables: [String] = ["Music"], index: String? = nil, region: String = "us-east-1",
                    account: String = "123456789012", service: String = "dynamodb", streams: Bool = false) -> String? {
            faults.decide(service: service, isStreams: streams, operation: operation, tables: tables, index: index, region: region, account: account)?.id
        }
        #expect(decide() == nil)
        #expect(decide() == "music")
        #expect(decide(region: "us-west-2") == nil)
        #expect(decide() == "music")
        #expect(decide() == nil)
        #expect(decide("GetRecords", tables: [], streams: true) == "streams")
        #expect(decide("GetRecords", tables: [], service: "sts") == nil)
        #expect(decide("Query", tables: ["Books"], index: "ByArtist") == "index")
        #expect(decide("Query", tables: ["Books"], index: "ByTitle") == nil)
        #expect(decide(account: "210987654321") == "other")
        #expect(faults.json.array?.first?["matched"] == .number("5") && faults.json.array?.first?["acted"] == .number("2"))

        func draws(seed: UInt64) -> [Bool] {
            let faults = DynamoDBStandInFaults(seed: seed)
            faults.replace([Rule(id: "half", probability: 0.5, action: .reset)])
            return (0..<64).map { _ in
                faults.decide(service: "dynamodb", isStreams: false, operation: "PutItem", tables: ["T"], index: nil, region: "us-east-1",
                              account: "123456789012") != nil
            }
        }
        #expect(draws(seed: 42) == draws(seed: 42))
        #expect(draws(seed: 42) != draws(seed: 43))
        #expect((16...48).contains(draws(seed: 42).filter { $0 }.count))

        let conflicts = DynamoDBStandInFaults(seed: 1)
        conflicts.replace([Rule(id: "c", action: .conflict)])
        #expect(conflicts.decide(service: "sts", isStreams: false, operation: "AssumeRole", tables: [], index: nil, region: "us-east-1",
                                 account: "123456789012") == nil)
    }

    @Test("Through the control endpoint: a throttle sends DynamoDB's throttling error with ThrottlingReasons naming the table or index ARN (throttlingReasons for ThrottlingException), an error its code and status, expire ExpiredTokenException, conflict TransactionConflictException or a TransactionCanceledException with a reason for each item, crc a checksum that doesn't match, and none of them reaches DynamoDB local; each is a fault event, GET faults counts them, DELETE faults ends them: catches fault replies a client can't tell from DynamoDB's")
    func replies() async throws {
        try await Support.withFront { standIn, local in
            let url = standIn.awsURL
            let keys = Support.keys
            let rules = """
                [{"id":"read","match":{"operation":"GetItem","table":"Music"},"action":"throttle"},
                 {"id":"index","match":{"operation":"Query","index":"ByArtist"},"action":"throttle","code":"ThrottlingException"},
                 {"id":"limit","match":{"operation":"PutItem","table":"Books"},"action":"throttle","code":"RequestLimitExceeded"},
                 {"id":"down","match":{"operation":"Scan"},"action":"error","code":"ServiceUnavailable","status":503,"message":"Try later."},
                 {"id":"keys","match":{"operation":"ListTables"},"action":"expire"},
                 {"id":"busy","match":{"operation":["UpdateItem","TransactWriteItems"]},"action":"conflict"},
                 {"id":"damage","match":{"operation":"DescribeLimits"},"action":"crc"}]
                """
            let loaded = try await Self.control(standIn, "POST", "faults", body: rules)
            #expect(loaded.status == 200 && loaded.json["rules"] == .number("7"))

            let read = try await Support.send(url, "GetItem", ["TableName": "Music", "Key": ["pk": ["S": "a"]]], credentials: keys)
            #expect(read.status == 400 && read.type == "com.amazonaws.dynamodb.v20120810#ProvisionedThroughputExceededException")
            #expect(read.message == DynamoDBStandInRules.provisionedThroughputExceeded.message())
            #expect(read.json["ThrottlingReasons"] == .array([["reason": "TableReadProvisionedThroughputExceeded",
                                                               "resource": "arn:aws:dynamodb:us-east-1:123456789012:table/Music"]]))
            #expect(DynamoDBRewriteCheck.crcMatches(read))

            let index = try await Support.send(url, "Query", ["TableName": "Music", "IndexName": "ByArtist", "KeyConditionExpression": "a = :a"],
                                               credentials: keys)
            #expect(index.code == "ThrottlingException" && index.json["ThrottlingReasons"] == nil)
            #expect(index.json["throttlingReasons"] == .array([["reason": "IndexReadMaxOnDemandThroughputExceeded",
                                                                "resource": "arn:aws:dynamodb:us-east-1:123456789012:table/Music/index/ByArtist"]]))
            let limit = try await Support.send(url, "PutItem", ["TableName": "Books", "Item": ["pk": ["S": "a"]]], credentials: keys)
            #expect(limit.code == "RequestLimitExceeded" && limit.message == DynamoDBStandInRules.requestLimitExceeded.message())
            #expect(limit.json["ThrottlingReasons"]?.array?.first?["reason"] == "TableWriteAccountLimitExceeded")

            let down = try await Support.send(url, "Scan", ["TableName": "Music"], credentials: keys)
            #expect(down.status == 503 && down.code == "ServiceUnavailable" && down.message == "Try later.")
            let expired = try await Support.send(url, "ListTables", [:], credentials: keys)
            #expect(expired.status == 400 && expired.type == "com.amazon.coral.service#ExpiredTokenException")

            let conflict = try await Support.send(url, "UpdateItem", ["TableName": "Music", "Key": ["pk": ["S": "a"]]], credentials: keys)
            #expect(conflict.code == "TransactionConflictException" && conflict.message == "Transaction is ongoing for the item")
            let canceled = try await Support.send(url, "TransactWriteItems", ["TransactItems": [
                ["Put": ["TableName": "Music", "Item": ["pk": ["S": "a"]]]], ["Delete": ["TableName": "Books", "Key": ["pk": ["S": "b"]]]],
            ]], credentials: keys)
            #expect(canceled.code == "TransactionCanceledException")
            #expect(canceled.message == "Transaction cancelled, please refer cancellation reasons for specific reasons [TransactionConflict, None]")
            #expect(canceled.json["CancellationReasons"] == .array([["Code": "TransactionConflict", "Message": "Transaction is ongoing for the item"],
                                                                    ["Code": "None"]]))

            let damaged = try await Support.send(url, "DescribeLimits", [:], credentials: keys)
            #expect(damaged.status == 200 && !DynamoDBRewriteCheck.crcMatches(damaged))
            #expect(local.received.map { String($0.target.split(separator: ".").last ?? "") } == ["DescribeLimits"])

            let listed = try await Self.control(standIn, "GET", "faults")
            #expect(listed.json["rules"]?.array?.map { $0["acted"] ?? .null } == Array(repeating: .number("1"), count: 5) + [.number("2"), .number("1")])
            #expect(Self.faults(standIn).map(\.id) == ["read", "index", "limit", "down", "keys", "busy", "busy", "damage"])
            #expect(Self.faults(standIn).map(\.action).first == "throttle")

            let bad = try await Self.control(standIn, "POST", "faults", body: #"[{"action":"melt"}]"#)
            #expect(bad.status == 400 && bad.json["message"]?.string?.hasPrefix("Fault rule “fault-1”") == true)
            let cleared = try await Self.control(standIn, "DELETE", "faults")
            #expect(cleared.status == 200)
            let after = try await Support.send(url, "GetItem", ["TableName": "Music", "Key": ["pk": ["S": "a"]]], credentials: keys)
            #expect(after.status == 200)
        }
    }

    @Test("A dropped connection gets no reply and a reset one only a status line and headers, a delay holds the reply for its milliseconds, and the awsRequest event of a dropped request has status 0: catches broken replies the stand-in can't make")
    func connections() async throws {
        try await Support.withFront { standIn, local in
            let url = standIn.awsURL
            let keys = Support.keys
            _ = try await Self.control(standIn, "POST", "faults", body: """
                [{"id":"gone","match":{"operation":"DeleteItem"},"action":"drop"},
                 {"id":"cut","match":{"operation":"BatchWriteItem"},"action":"reset"},
                 {"id":"slow","match":{"operation":"DescribeLimits"},"action":"delay","ms":300}]
                """)
            await #expect(throws: (any Error).self) {
                _ = try await Support.send(url, "DeleteItem", ["TableName": "Music", "Key": ["pk": ["S": "a"]]], credentials: keys)
            }
            await #expect(throws: (any Error).self) {
                _ = try await Support.send(url, "BatchWriteItem", ["RequestItems": ["Music": []]], credentials: keys)
            }
            let started = ContinuousClock.now
            let slow = try await Support.send(url, "DescribeLimits", [:], credentials: keys)
            #expect(slow.status == 200 && ContinuousClock.now - started >= .milliseconds(300))
            #expect(!local.received.contains { $0.target.hasSuffix(".DeleteItem") || $0.target.hasSuffix(".BatchWriteItem") })
            #expect(Support.requests(standIn).contains { $0.text("action") == "DeleteItem" && $0.number("status") == 0 })
            #expect(Set(Self.faults(standIn).map(\.action)).isSuperset(of: ["drop", "reset", "delay"]))
        }
    }

    @Test("--faults loads the run's rules at start, and a file that can't be used stops the start with a sentence naming it: catches a run that starts without the faults it was given")
    func rulesFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-faults-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = folder.appendingPathComponent("good.json")
        try Data(#"[{"id":"start","match":{"operation":"ListTables"},"action":"error"}]"#.utf8).write(to: good)
        try await Support.withFront({ $0.faultsFile = good.path; $0.seed = 3 }) { standIn, _ in
            #expect(standIn.front.faults.rules.map(\.id) == ["start"])
            let reply = try await Support.send(standIn.awsURL, "ListTables", [:], credentials: Support.keys)
            #expect(reply.status == 500 && reply.code == "InternalServerError" && reply.message == "Internal server error")
        }
        let bad = folder.appendingPathComponent("bad.json")
        try Data(#"[{"id":"oops","action":"throttle","probability":3}]"#.utf8).write(to: bad)
        do {
            _ = try await Support.withFront({ $0.faultsFile = bad.path }) { _, _ in Issue.record("A bad rules file was taken") }
        } catch let error as DynamoDBStandInStartError {
            #expect(error.message == "The fault rules in \(bad.path) can't be used. Fault rule “oops”: “probability” is from 0 to 1.")
        }
    }

    // MARK: Capacity

    /// A fake DynamoDB local with a provisioned table (1 RCU, 1 WCU) with a global secondary index (2 RCU), and an on-demand
    /// one with at most 1 read unit a second; each read consumes 2 units, each write 1.
    static func capacityLocal(_ target: String, _ body: DynamoDBStandInJSON) -> (Int, String) {
        let operation = String(target.split(separator: ".").last ?? "")
        let table = body["TableName"]?.string ?? ""
        switch operation {
        case "DescribeTable":
            if table == "Provisioned" {
                return (200, """
                    {"Table":{"TableName":"Provisioned","TableStatus":"ACTIVE","BillingModeSummary":{"BillingMode":"PROVISIONED"},
                     "ProvisionedThroughput":{"ReadCapacityUnits":1,"WriteCapacityUnits":1},
                     "GlobalSecondaryIndexes":[{"IndexName":"ByName","IndexStatus":"ACTIVE","ProvisionedThroughput":{"ReadCapacityUnits":2,"WriteCapacityUnits":1}}]}}
                    """)
            }
            return (200, """
                {"Table":{"TableName":"OnDemand","TableStatus":"ACTIVE","BillingModeSummary":{"BillingMode":"PAY_PER_REQUEST"},
                 "ProvisionedThroughput":{"ReadCapacityUnits":0,"WriteCapacityUnits":0},"OnDemandThroughput":{"MaxReadRequestUnits":1,"MaxWriteRequestUnits":-1}}}
                """)
        case "GetItem", "Query":
            let index = body["IndexName"]?.string
            let share = index.map { #","GlobalSecondaryIndexes":{"\#($0)":{"ReadCapacityUnits":2.0,"CapacityUnits":2.0}}"# } ?? ""
            let table = index == nil ? #""Table":{"ReadCapacityUnits":2.0,"CapacityUnits":2.0}"# : #""Table":{"ReadCapacityUnits":0.0,"CapacityUnits":0.0}"#
            return (200, #"{"Items":[],"ConsumedCapacity":{"TableName":"\#(body["TableName"]?.string ?? "")","CapacityUnits":2.0,\#(table)\#(share)}}"#)
        case "PutItem":
            return (200, #"{"ConsumedCapacity":{"TableName":"\#(table)","CapacityUnits":1.0,"Table":{"WriteCapacityUnits":1.0,"CapacityUnits":1.0}}}"#)
        default:
            return (200, "{}")
        }
    }

    @Test("With capacity enforced, a provisioned table's reads go through while it has capacity left and are then throttled with ProvisionedThroughputExceededException naming the table, a global secondary index has its own capacity, waiting refills them, and an on-demand table's maximum throttles with ThrottlingException; without enforcement nothing is throttled, and the caller gets no ConsumedCapacity it didn't ask for: catches throttling the app's retries never meet locally")
    func capacity() async throws {
        let clock = LockedValue(Date(timeIntervalSince1970: 1_765_000_000))
        try await Support.withFront({ $0.enforcesCapacity = true }, answer: Self.capacityLocal) { standIn, _ in
            standIn.front.state(DynamoDBStandInCapacity.self).setClock { clock.value }
            let url = standIn.awsURL
            let keys = Support.keys
            func get(_ table: String) async throws -> Support.Reply {
                try await Support.send(url, "GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "a"]]], credentials: keys)
            }
            let first = try await get("Provisioned")
            #expect(first.status == 200 && first.json["ConsumedCapacity"] == nil)
            let throttled = try await get("Provisioned")
            #expect(throttled.code == "ProvisionedThroughputExceededException")
            #expect(throttled.json["ThrottlingReasons"] == .array([["reason": "TableReadProvisionedThroughputExceeded",
                                                                    "resource": "arn:aws:dynamodb:us-east-1:123456789012:table/Provisioned"]]))
            // The index keeps its own: two units a second, one second's worth to start.
            let byName = try await Support.send(url, "Query", ["TableName": "Provisioned", "IndexName": "ByName", "KeyConditionExpression": "n = :n"],
                                                credentials: keys)
            #expect(byName.status == 200)
            let indexThrottled = try await Support.send(url, "Query", ["TableName": "Provisioned", "IndexName": "ByName", "KeyConditionExpression": "n = :n"],
                                                        credentials: keys)
            #expect(indexThrottled.json["ThrottlingReasons"]?.array?.first?["reason"] == "IndexReadProvisionedThroughputExceeded")
            // Writes have their own bucket.
            let put = try await Support.send(url, "PutItem", ["TableName": "Provisioned", "Item": ["pk": ["S": "a"]]], credentials: keys)
            #expect(put.status == 200)

            clock.withLock { $0 += 1.5 }
            #expect(try await get("Provisioned").status == 200)
            clock.withLock { $0 += 0.5 }
            #expect(try await get("Provisioned").code == "ProvisionedThroughputExceededException")

            #expect(try await get("OnDemand").status == 200)
            let maximum = try await get("OnDemand")
            #expect(maximum.code == "ThrottlingException")
            #expect(maximum.json["throttlingReasons"]?.array?.first?["reason"] == "TableReadMaxOnDemandThroughputExceeded")
            #expect(try await Support.send(url, "PutItem", ["TableName": "OnDemand", "Item": ["pk": ["S": "a"]]], credentials: keys).status == 200)
        }
        try await Support.withFront(answer: Self.capacityLocal) { standIn, _ in
            for _ in 0..<4 {
                let reply = try await Support.send(standIn.awsURL, "GetItem", ["TableName": "Provisioned", "Key": ["pk": ["S": "a"]]],
                                                   credentials: Support.keys)
                #expect(reply.status == 200)
            }
        }
    }

    @Test("Requests are read for the tables and index they use: batches' and transactions' tables, Query's index, and the table after FROM, INTO or UPDATE in a PartiQL statement; ExecuteStatement is a read when it's a SELECT: catches capacity charged to the wrong table")
    func targets() {
        #expect(DynamoDBStandInCapacity.statementTarget(#"SELECT * FROM "Music"."ByArtist" WHERE a = ?"#) == .init(table: "Music", index: "ByArtist"))
        #expect(DynamoDBStandInCapacity.statementTarget(#"insert into "Books" value {'pk': 'a'}"#) == .init(table: "Books"))
        #expect(DynamoDBStandInCapacity.statementTarget("UPDATE Music SET a = 1 WHERE pk = 'a'") == .init(table: "Music"))
        #expect(DynamoDBStandInCapacity.statementTarget(#"DELETE FROM "my-table.v2" WHERE pk = 'a'"#) == .init(table: "my-table.v2"))
        #expect(DynamoDBStandInCapacity.statementTarget("EXISTS(SELECT") == nil)
        let limits = DynamoDBStandInCapacity.limits(from: [
            "BillingModeSummary": ["BillingMode": "PROVISIONED"], "ProvisionedThroughput": ["ReadCapacityUnits": 5, "WriteCapacityUnits": 0],
            "GlobalSecondaryIndexes": [["IndexName": "G", "ProvisionedThroughput": ["ReadCapacityUnits": 3, "WriteCapacityUnits": 2]]],
        ], at: Date())
        #expect(limits.table.read == 5 && limits.table.write == nil && limits.table.burstSeconds == 300 && !limits.table.isOnDemand)
        #expect(limits.indexes["G"]?.read == 3 && limits.indexes["G"]?.write == 2)
    }
}

/// Whether a reply's `x-amz-crc32` is its body's.
enum DynamoDBRewriteCheck {
    static func crcMatches(_ reply: DynamoDBStandInTestSupport.Reply) -> Bool {
        reply.headers["x-amz-crc32"] == DynamoDBStandInRewrite.crc32(reply.body)
    }
}
