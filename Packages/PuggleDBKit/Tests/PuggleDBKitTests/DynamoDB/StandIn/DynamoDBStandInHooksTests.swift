import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

private typealias Support = DynamoDBStandInTestSupport

@Suite("DynamoDB stand-in hooks, capacity and control")
struct DynamoDBStandInHooksTests {
    @Test("Members are found, set, added and taken out on the bytes, with the commas right, and braces, brackets and escaped quotes inside strings don't confuse the scan: catches an item rewritten while a member beside it changes")
    func bytes() {
        let body = Data(#"{"Item":{"s":{"S":"a \"}\" [x], {y}"},"n":{"N":"1.50"}}, "ReturnValues" : "ALL_OLD","Key":{"k":{"N":"7"}}}"#.utf8)
        let members = DynamoDBStandInJSONBytes.members(body) ?? []
        #expect(members.map(\.key) == ["Item", "ReturnValues", "Key"])
        #expect(DynamoDBStandInJSONBytes.value(of: "ReturnValues", in: body) == Data(#""ALL_OLD""#.utf8))
        let item = #"{"Item":{"s":{"S":"a \"}\" [x], {y}"},"n":{"N":"1.50"}}"#
        #expect(String(decoding: DynamoDBStandInJSONBytes.removing("ReturnValues", from: body), as: UTF8.self)
            == item + #", "Key":{"k":{"N":"7"}}}"#)
        #expect(String(decoding: DynamoDBStandInJSONBytes.removing("Key", from: body), as: UTF8.self) == item + #", "ReturnValues" : "ALL_OLD"}"#)
        #expect(String(decoding: DynamoDBStandInJSONBytes.removing("Item", from: body), as: UTF8.self)
            == #"{"ReturnValues" : "ALL_OLD","Key":{"k":{"N":"7"}}}"#)
        #expect(String(decoding: DynamoDBStandInJSONBytes.removing("Only", from: Data(#"{ "Only": [1, {"a":"]"}] }"#.utf8)), as: UTF8.self) == "{  }")
        #expect(DynamoDBStandInJSONBytes.removing("Missing", from: body) == body)
        #expect(String(decoding: DynamoDBStandInJSONBytes.setting("ReturnValues", to: Data(#""NONE""#.utf8), in: body), as: UTF8.self)
            == item + #", "ReturnValues" : "NONE","Key":{"k":{"N":"7"}}}"#)
        #expect(String(decoding: DynamoDBStandInJSONBytes.setting("ReturnConsumedCapacity", to: Data(#""INDEXES""#.utf8), in: Data("{}".utf8)), as: UTF8.self)
            == #"{"ReturnConsumedCapacity":"INDEXES"}"#)
        #expect(String(decoding: DynamoDBStandInJSONBytes.setting("A", to: Data("1".utf8), in: Data(#" {"B":2}"#.utf8)), as: UTF8.self) == #" {"A":1,"B":2}"#)
        #expect(DynamoDBStandInJSONBytes.members(Data(#"{"a":"#.utf8)) == nil)
        #expect(DynamoDBStandInJSONBytes.setting("A", to: Data("1".utf8), in: Data("[1]".utf8)) == Data("[1]".utf8))
        let capacity = Data(#"[{"TableName":"T","CapacityUnits":2.0,"Table":{"CapacityUnits":1.0},"GlobalSecondaryIndexes":{"G":{"CapacityUnits":1.0}}},{"TableName":"U","CapacityUnits":0.5}]"#.utf8)
        #expect(String(decoding: DynamoDBStandInJSONBytes.removing(members: ["Table", "GlobalSecondaryIndexes", "LocalSecondaryIndexes"], fromEach: capacity),
                       as: UTF8.self) == #"[{"TableName":"T","CapacityUnits":2.0},{"TableName":"U","CapacityUnits":0.5}]"#)
    }

    @Test("Operations that report capacity reach DynamoDB local asking for INDEXES, item bytes untouched; the caller gets none, the totals or all of it as it asked, and a value DynamoDB doesn't know is passed on for DynamoDB local to refuse: catches observers missing per-index capacity or callers getting capacity they didn't ask for")
    func capacity() async throws {
        let reply = #"{"Attributes":{"n":{"N":"1.50"}},"ConsumedCapacity":{"TableName":"T","CapacityUnits":2.0,"Table":{"CapacityUnits":1.0},"GlobalSecondaryIndexes":{"G":{"CapacityUnits":1.0}}}}"#
        try await Support.withFront(answer: { target, _ in target.hasSuffix(".PutItem") ? (200, reply) : (200, "{}") }) { standIn, local in
            let item = Data(#"{"TableName":"T","Item":{"k":{"S":"x"},"n":{"N":"1.50"}}}"#.utf8)
            let none = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.PutItem", body: item, credentials: Support.keys)
            #expect(none.status == 200 && none.text == #"{"Attributes":{"n":{"N":"1.50"}}}"#)
            #expect(local.received.last?.text == #"{"ReturnConsumedCapacity":"INDEXES","TableName":"T","Item":{"k":{"S":"x"},"n":{"N":"1.50"}}}"#)

            let total = Data(#"{"TableName":"T","ReturnConsumedCapacity":"TOTAL","Item":{"k":{"S":"x"}}}"#.utf8)
            let totals = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.PutItem", body: total, credentials: Support.keys)
            #expect(totals.text == #"{"Attributes":{"n":{"N":"1.50"}},"ConsumedCapacity":{"TableName":"T","CapacityUnits":2.0}}"#)
            #expect(local.received.last?.text == #"{"TableName":"T","ReturnConsumedCapacity":"INDEXES","Item":{"k":{"S":"x"}}}"#)

            let indexes = Data(#"{"TableName":"T","ReturnConsumedCapacity":"INDEXES","Item":{"k":{"S":"x"}}}"#.utf8)
            let all = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.PutItem", body: indexes, credentials: Support.keys)
            #expect(all.text == reply)
            #expect(Support.crc32(all) == all.headers["x-amz-crc32"])

            let unknown = Data(#"{"TableName":"T","ReturnConsumedCapacity":"SOME","Item":{"k":{"S":"x"}}}"#.utf8)
            _ = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.PutItem", body: unknown, credentials: Support.keys)
            #expect(local.received.last?.body == unknown)

            let list = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys)
            #expect(list.status == 200 && local.received.last?.text == "{}")
        }
    }

    @Test("The control endpoint answers only with the run's token (404 otherwise, as for a path that isn't there), settles on POST settle and records each command; the summary names it: catches a control path anyone on the Mac could drive")
    func control() async throws {
        try await Support.withFront { standIn, _ in
            let summary = standIn.summary
            let base = try #require(summary.controlURL)
            let token = try #require(summary.controlToken)
            #expect(base == standIn.awsURL + "/_puggledb" && token.count == 32 && token.allSatisfy(\.isHexDigit))
            #expect(summary.environment["PUGGLEDB_LIVE_DYNAMODB_CONTROL"] == base && summary.environment["PUGGLEDB_LIVE_DYNAMODB_CONTROL_TOKEN"] == token)
            func post(_ command: String, token: String?, method: String = "POST") async throws -> Support.Reply {
                var request = URLRequest(url: URL(string: base + "/" + command)!)
                request.httpMethod = method
                if let token { request.setValue(token, forHTTPHeaderField: "X-PuggleDB-Control") }
                return try await Support.transfer(request)
            }
            #expect(try await post("settle", token: nil).status == 404)
            #expect(try await post("settle", token: String(token.reversed())).status == 404)
            let settled = try await post("settle", token: token)
            #expect(settled.status == 200 && settled.json["settled"] == .bool(true))
            #expect(try await post("nothing", token: token).status == 404)
            #expect(try await post("settle", token: token, method: "GET").status == 404)
            #expect(standIn.events.recorded.filter { $0.name == "control" }.compactMap { $0.text("command") }
                == ["POST settle", "POST nothing", "GET settle"])
            await standIn.settle()
        }
    }

    @Test("The control endpoint's settle, refresh-counts and faults act only on the tables and accounts the URL names, and on the whole run when it names none; expire ends only the named access keys or the named account's temporary keys: catches one live suite's command ending another's CREATING table, taking its fault rules away or expiring its session")
    func scopedControl() async throws {
        try await DynamoDBStandInTableStatusTests.withTables({ $0.createSeconds = 10 }) { standIn, _, _ in
            let summary = standIn.summary
            let base = try #require(summary.controlURL)
            func control(_ method: String, _ path: String, body: String? = nil) async throws -> Support.Reply {
                var request = URLRequest(url: URL(string: base + "/" + path)!)
                request.httpMethod = method
                request.setValue(summary.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
                request.httpBody = body.map { Data($0.utf8) }
                return try await Support.transfer(request)
            }
            func status(_ name: String) async throws -> DynamoDBStandInJSON? {
                try await DynamoDBStandInTableStatusTests.send(standIn, "DescribeTable", ["TableName": .string(name)]).json["Table"]?["TableStatus"]
            }
            for name in ["Mine", "Theirs"] {
                var body = DynamoDBStandInTableStatusTests.music
                body["TableName"] = .string(name)
                _ = try await DynamoDBStandInTableStatusTests.send(standIn, "CreateTable", body)
            }
            let settled = try await control("POST", "settle?table=Mine")
            #expect(settled.json == ["settled": true, "scope": ["tables": ["Mine"]]])
            #expect(try await status("Mine") == "ACTIVE")
            #expect(try await status("Theirs") == "CREATING")
            _ = try await control("POST", "settle?account=210987654321")
            #expect(try await status("Theirs") == "CREATING")

            let mine = #"[{"id":"mine","match":{"operation":"GetItem"},"action":"throttle"}]"#
            #expect(try await control("POST", "faults?table=Mine", body: mine).json["scope"] == ["tables": ["Mine"]])
            _ = try await control("POST", "faults?table=Theirs", body: #"[{"id":"theirs","match":{"table":"Theirs"},"action":"throttle"}]"#)
            #expect(standIn.front.faults.rules.map(\.id) == ["mine", "theirs"])
            #expect(standIn.front.faults.rules.map(\.match.tables) == [["Mine"], ["Theirs"]])
            #expect(try await control("GET", "faults?table=Theirs").json["rules"]?.array?.map { $0["id"] } == ["theirs"])
            _ = try await control("POST", "faults?table=Mine", body: "[]")
            #expect(standIn.front.faults.rules.map(\.id) == ["theirs"])
            _ = try await control("DELETE", "faults?table=Theirs")
            #expect(standIn.front.faults.rules.isEmpty)
            #expect(try await control("POST", "settle").json["scope"] == "everything")
            #expect(try await status("Theirs") == "ACTIVE")

            let role = try #require(summary.roleARN)
            func session(_ name: String) async throws -> AWSCredentials {
                let assumed = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": name], credentials: Support.keys)
                return try #require(assumed.credentials, "\(assumed.text)")
            }
            let first = try await session("first")
            let second = try await session("second")
            _ = try await control("POST", "expire?accessKeyId=" + first.accessKeyID)
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: first).code == "ExpiredTokenException")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: second).status == 200)
            _ = try await control("POST", "expire?account=210987654321")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: second).status == 200)
            _ = try await control("POST", "expire?account=123456789012")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: second).code == "ExpiredTokenException")
            let third = try await session("third")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: third).status == 200)
        }
    }

    @Test("The control endpoint's GET events gives the events recorded after a number, each with its number, and the last number given, changing nothing: catches a sandboxed app's live self-test, which can't read the events file, missing what reached the stand-in")
    func eventsRead() async throws {
        try await DynamoDBStandInTableStatusTests.withTables({ _ in }) { standIn, _, _ in
            let summary = standIn.summary
            let base = try #require(summary.controlURL)
            func events(_ query: String) async throws -> DynamoDBStandInJSON {
                var request = URLRequest(url: try #require(URL(string: base + "/events" + query)))
                request.setValue(summary.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
                let reply = try await Support.transfer(request)
                #expect(reply.status == 200)
                return reply.json
            }
            func number(_ json: DynamoDBStandInJSON?) -> Int? {
                if case .number(let text)? = json { Int(text) } else { nil }
            }
            let first = try await events("")
            let before = try #require(number(first["last"]))
            #expect(number(first["events"]?.array?.last?["n"]) == before)
            _ = try await DynamoDBStandInTableStatusTests.send(standIn, "ListTables")
            let after = try await events("?after=\(before)")
            let listed = after["events"]?.array?.filter { $0["event"] == "awsRequest" } ?? []
            #expect(listed.map { $0["action"] } == ["ListTables"] && number(listed.first?["status"]) == 200)
            #expect(after["events"]?.array?.allSatisfy { (number($0["n"]) ?? 0) > before } == true)
            let last = try #require(number(after["last"]))
            #expect(try await events("?after=\(last)")["events"]?.array?.filter { $0["event"] != "control" }.isEmpty == true)
            #expect(standIn.events.recorded.count == standIn.events.recorded(after: 0).events.count)
        }
    }

    @Test("The timings default to the stand-in design's values: catches a backup or export that takes minutes in a test")
    func timings() {
        let configuration = DynamoDBStandInConfiguration(localURL: "http://127.0.0.1:1")
        #expect([configuration.backupSeconds, configuration.restoreSeconds, configuration.exportSeconds, configuration.importSeconds,
                 configuration.pitrLagSeconds, configuration.replicaSeconds, configuration.incrementalExportMinimumSeconds] == [1, 2, 2, 2, 300, 3, 900])
    }
}

extension DynamoDBStandInTestSupport {
    /// The decimal CRC-32 of a reply's body, as `x-amz-crc32` carries it.
    static func crc32(_ reply: Reply) -> String {
        DynamoDBStandInRewrite.crc32(reply.body)
    }
}
