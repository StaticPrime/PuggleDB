@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// PuggleDB's own DynamoDB client against the stand-in's front, as a connection uses it: each request signed for the
/// host the connection's settings name (regional, FIPS, dual-stack, account-based, GovCloud, China) with the account's
/// keys or a role's session, and handed to the front exactly as signed, only at the front's address.
@Suite("Live: DynamoDB stand-in through PuggleDB's client", .enabled(if: DynamoDBLive.isAvailable), .serialized, .timeLimit(.minutes(2)))
struct DynamoDBStandInClientLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// A client for `profile` whose requests, signed for the host the profile names, go to the front as they are: the
    /// front checks each signature against the host it was made for, whatever address it came to. `address` is the run's
    /// front unless a test gives the front of a stand-in of its own.
    static func client(_ profile: DynamoDBProfile, keys: AWSCredentials, account: String? = DynamoDBLive.account,
                       front address: String? = DynamoDBLive.awsURL) throws -> DynamoDBClient {
        let front = try #require(address.flatMap { URL(string: $0) })
        let exchange = DynamoDBClosureExchange { request in
            var forwarded = URLRequest(url: front, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            forwarded.httpMethod = "POST"
            forwarded.httpBody = request.body
            for (name, value) in request.headers where name != "host" { forwarded.setValue(value, forHTTPHeaderField: name) }
            let reply = try await Support.transfer(forwarded)
            return DynamoDBExchangeReply(status: reply.status, headers: reply.headers, body: reply.body)
        }
        var client = DynamoDBClient(profile: profile, credentials: AWSStaticCredentialsProvider(keys, accountID: account), transport: .exchange(exchange))
        client.retryPolicy = DynamoDBRetryPolicy(maxAttempts: 1)
        return client
    }

    static func deleteTable(_ table: String, keys: AWSCredentials) async throws {
        _ = try await Support.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: keys)
    }

    /// The `awsRequest` events of `action` matching `include`, once `done` holds for them.
    static func requests(_ action: String, where include: @escaping (DynamoDBStandInEvent) -> Bool,
                         until done: @escaping ([DynamoDBStandInEvent]) -> Bool) async -> [DynamoDBStandInEvent] {
        let matching = { (events: [DynamoDBStandInEvent]) in events.filter { $0.name == "awsRequest" && $0.text("action") == action && include($0) } }
        return matching(await DynamoDBLive.events(until: { done(matching($0)) }))
    }

    @Test("PuggleDB's client writes, reads and describes one table through the regional, FIPS, dual-stack, FIPS dual-stack and account-based hosts of the account's region, and the front takes each request as signed for that host; in GovCloud and China it signs for those partitions' own hosts: catches the client and the front disagreeing about a host's name or its signature")
    func hostForms() async throws {
        let keys = try #require(DynamoDBLive.credentials)
        let account = try #require(DynamoDBLive.account)
        let region = DynamoDBLive.region
        let table = try await DynamoDBLive.makeTable("client", credentials: keys)
        let forms: [(kind: String, profile: DynamoDBProfile)] = [
            ("regional", DynamoDBProfile(deployment: .aws, region: region)),
            ("fips", DynamoDBProfile(deployment: .aws, region: region, usesFIPS: true)),
            ("dual-stack", DynamoDBProfile(deployment: .aws, region: region, usesDualStack: true)),
            ("fips-dual-stack", DynamoDBProfile(deployment: .aws, region: region, usesFIPS: true, usesDualStack: true)),
            ("account", DynamoDBProfile(deployment: .aws, region: region, accountIDEndpointMode: .required, accountID: account)),
        ]
        for (index, form) in forms.enumerated() {
            let client = try Self.client(form.profile, keys: keys)
            let item: DynamoDBItem = ["pk": .string("form#\(index)"), "kind": .string(form.kind), "n": .number(DynamoDBNumber(index))]
            _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: item))
            let read = try await client.send(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("form#\(index)")], consistentRead: true))
            #expect(read.item == item, "\(form.kind)")
            let described = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
            #expect(described.tableARN == "arn:aws:dynamodb:\(region):\(account):table/\(table)", "\(form.kind)")
        }
        let wanted = Set(forms.map(\.kind))
        let reads = await Self.requests("GetItem", where: { $0.text("table") == table }, until: { Set($0.compactMap { $0.text("hostKind") }) == wanted })
        #expect(Set(reads.compactMap { $0.text("hostKind") }) == wanted)
        #expect(reads.allSatisfy { $0.number("status") == 200 && $0.text("account") == account })

        let partitions = ["us-gov-west-1": "dynamodb.us-gov-west-1.amazonaws.com", "cn-north-1": "dynamodb.cn-north-1.amazonaws.com.cn"]
        for (other, _) in partitions {
            let listed = try await Self.client(DynamoDBProfile(deployment: .aws, region: other), keys: keys).send(DynamoDBListTablesRequest())
            #expect(!listed.tableNames.contains(table), "\(other)")
        }
        let lists = await Self.requests("ListTables", where: { partitions.keys.contains($0.text("region") ?? "") },
                                        until: { Set($0.compactMap { $0.text("region") }) == Set(partitions.keys) })
        for (other, host) in partitions {
            #expect(lists.contains { $0.text("region") == other && $0.text("host") == host && $0.text("hostKind") == "regional" && $0.number("status") == 200 },
                    "\(other)")
        }
        try await Self.deleteTable(table, keys: keys)
    }

    @Test("A role's session signs PuggleDB's client's requests with its token, at the regional host and at the account-based one its account names, and sees the account's tables; AWS's errors come back as DynamoDBError with DynamoDB's own code: a table that isn't there, and a wrong secret, which the client counts as the keys failing: catches session tokens lost between the client and the front, or errors the client can't read")
    func sessionsAndErrors() async throws {
        let keys = try #require(DynamoDBLive.credentials)
        let account = try #require(DynamoDBLive.account)
        let url = try #require(DynamoDBLive.awsURL)
        let region = DynamoDBLive.region
        let table = try await DynamoDBLive.makeTable("session", credentials: keys)
        if DynamoDBLive.hasSignIn {
            let role = try #require(DynamoDBLive.roleARN)
            let session = try await Support.sts(url, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "client"], credentials: keys)
            let temporary = try #require(session.credentials, "\(session.text)")
            #expect(temporary.sessionToken?.isEmpty == false)
            for profile in [DynamoDBProfile(deployment: .aws, region: region),
                            DynamoDBProfile(deployment: .aws, region: region, accountIDEndpointMode: .preferred)] {
                let client = try Self.client(profile, keys: temporary, account: account)
                let listed = try await client.send(DynamoDBListTablesRequest())
                #expect(listed.tableNames.contains(table))
                let described = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
                #expect(described.tableARN == "arn:aws:dynamodb:\(region):\(account):table/\(table)")
            }
            let described = await Self.requests("DescribeTable", where: { $0.text("table") == table },
                                                until: { Set($0.compactMap { $0.text("hostKind") }) == ["regional", "account"] })
            #expect(Set(described.compactMap { $0.text("hostKind") }) == ["regional", "account"])
        }

        let client = try Self.client(DynamoDBProfile(deployment: .aws, region: region), keys: keys)
        do {
            _ = try await client.send(DynamoDBDescribeTableRequest(tableName: "puggledb-no-such-table"))
            Issue.record("DescribeTable of a table that isn't there succeeded")
        } catch let error as DynamoDBError {
            #expect(error.code == "ResourceNotFoundException" && error.status == 400 && error.requestID != nil && !error.message.isEmpty)
            #expect(!error.isCredentialFailure && !error.isThrottling && !error.isServerFault)
        }
        let wrong = try Self.client(DynamoDBProfile(deployment: .aws, region: region),
                                    keys: AWSCredentials(accessKeyID: keys.accessKeyID, secretAccessKey: "wrong"))
        do {
            _ = try await wrong.send(DynamoDBListTablesRequest())
            Issue.record("A wrong secret was taken")
        } catch let error as DynamoDBError {
            #expect(error.code == "InvalidSignatureException" && error.isCredentialFailure)
        }
        try await Self.deleteTable(table, keys: keys)
    }
}
