@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// PuggleDB's DynamoDB connections as a person sets them up, by AWS's own names over TLS, reaching the stand-in through
/// its HTTPS proxy with the run's CA trusted: the proxy tunnels only AWS's names into the TLS listener, so nothing a test
/// sends leaves the Mac.
///
/// Every test first sends a request by a VPC endpoint's name, which has no address outside AWS: it can only be answered
/// through the proxy, and the proxy's `proxyConnect` event shows it was. Until it is, no request names a real AWS host.
/// Each holds the AWS test hooks alone and cleared (`AWSTestHooks.exclusive`), so a suite that sends AWS's hosts to the
/// stand-in's address meanwhile (the DAX live tests) can't take its requests around the proxy.
@Suite("Live: DynamoDB stand-in by AWS's names over TLS, through its proxy", .enabled(if: DynamoDBLive.isAvailable && DynamoDBLive.proxyAddress != nil),
       .serialized, .timeLimit(.minutes(2)))
struct DynamoDBStandInTLSLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// A VPC interface endpoint's name in the run's region: covered by the run's certificate, unknown to every DNS.
    static var vpcEndpoint: String { "vpce-0puggledb-standin.dynamodb.\(DynamoDBLive.region).vpce.amazonaws.com" }

    /// `profile` with the account's access key, going through the proxy at `proxy` ("127.0.0.1:P"), with the run's CA
    /// trusted unless `trustsCA` is false.
    static func configured(_ profile: DynamoDBProfile, proxy: String? = DynamoDBLive.proxyAddress, username: String = "",
                           trustsCA: Bool = true) throws -> DynamoDBProfile {
        let keys = try #require(DynamoDBLive.credentials)
        let address = try #require(proxy)
        let port = try #require(address.split(separator: ":").last.flatMap { Int($0) })
        var profile = profile
        profile.aws = AWSConnectionSettings(keys: .accessKey(accessKeyID: keys.accessKeyID))
        profile.proxy = ProxySettings(kind: .httpConnect, host: "127.0.0.1", port: port, username: username)
        if trustsCA {
            let pem = try String(contentsOfFile: try #require(DynamoDBLive.caPath), encoding: .utf8)
            profile.tls = TLSSettings(caCertificate: CACertificate(fileName: "dynamodb-standin-ca.pem", pem: pem))
        }
        profile.maxAttempts = 1
        profile.requestTimeoutSeconds = 20
        return profile
    }

    /// A session for `profile` as the app opens one, with the account's secret and `proxyPassword`.
    static func connect(_ profile: DynamoDBProfile, proxyPassword: String? = nil) async throws -> DynamoDBSession {
        let keys = try #require(DynamoDBLive.credentials)
        return try await DynamoDBConnector().connect(profile: profile,
                                                     secrets: ConnectionSecrets(proxyPassword: proxyPassword, awsSecretAccessKey: keys.secretAccessKey))
    }

    /// A custom endpoint at the run's VPC endpoint name.
    static var vpcProfile: DynamoDBProfile {
        DynamoDBProfile(deployment: .customEndpoint, endpointURL: "https://\(vpcEndpoint)")
    }

    /// The proxy's `proxyConnect` events for `host` ("name:443"), once there are `count` of them, in `events`.
    static func connects(_ host: String, count: Int = 1, in events: @escaping () async -> [DynamoDBStandInEvent]) async -> [DynamoDBStandInEvent] {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let found = await events().filter { $0.name == "proxyConnect" && $0.text("host") == host }
            if found.count >= count || Date() > deadline { return found }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Lists tables by the VPC endpoint's name, and says whether the proxy carried it: what every test checks before
    /// any request names a real AWS host.
    static func proxyCarries(_ profile: DynamoDBProfile, proxyPassword: String? = nil,
                             events: @escaping () async -> [DynamoDBStandInEvent] = { DynamoDBLive.events() }) async throws -> Bool {
        let before = await events().filter { $0.name == "proxyConnect" && $0.text("host") == "\(vpcEndpoint):443" }.count
        let session = try await connect(profile, proxyPassword: proxyPassword)
        defer { session.client.transport.close() }
        _ = try await session.client.send(DynamoDBListTablesRequest())
        let connects = await connects("\(vpcEndpoint):443", count: before + 1, in: events)
        return connects.count > before && connects.last.map { $0.flag("allowed") == true } == true
    }

    @Test("A connection set to use the stand-in's proxy, with the run's CA, writes and reads through the regional, FIPS, dual-stack, FIPS dual-stack, account-based and VPC endpoint names of the account's region, and lists tables by GovCloud's and China's names: each a CONNECT to that name on 443, TLS with that name's certificate, and a request the front takes as signed for that name: catches the client's host names, its TLS checks or its proxy handling going wrong where only AWS's own names show it")
    func everyHostForm() async throws {
        try await AWSTestHooks.exclusive {
            let keys = try #require(DynamoDBLive.credentials)
            let account = try #require(DynamoDBLive.account)
            let region = DynamoDBLive.region
            guard try await Self.proxyCarries(try Self.configured(Self.vpcProfile)) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy; no request names a real AWS host")
                return
            }
            let table = try await DynamoDBLive.makeTable("tls", credentials: keys)
            let forms: [(kind: String, host: String, profile: DynamoDBProfile)] = [
                ("vpc-endpoint", Self.vpcEndpoint, Self.vpcProfile),
                ("regional", "dynamodb.\(region).amazonaws.com", DynamoDBProfile(deployment: .aws, region: region)),
                ("fips", "dynamodb-fips.\(region).amazonaws.com", DynamoDBProfile(deployment: .aws, region: region, usesFIPS: true)),
                ("dual-stack", "dynamodb.\(region).api.aws", DynamoDBProfile(deployment: .aws, region: region, usesDualStack: true)),
                ("fips-dual-stack", "dynamodb-fips.\(region).api.aws", DynamoDBProfile(deployment: .aws, region: region, usesFIPS: true, usesDualStack: true)),
                ("account", "\(account).ddb.\(region).amazonaws.com",
                 DynamoDBProfile(deployment: .aws, region: region, accountIDEndpointMode: .required, accountID: account)),
            ]
            for (index, form) in forms.enumerated() {
                let session = try await Self.connect(try Self.configured(form.profile))
                defer { session.client.transport.close() }
                let item: DynamoDBItem = ["pk": .string("tls#\(index)"), "kind": .string(form.kind)]
                _ = try await session.client.send(DynamoDBPutItemRequest(tableName: table, item: item))
                let read = try await session.client.send(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("tls#\(index)")], consistentRead: true))
                #expect(read.item == item, "\(form.kind)")
            }
            let wanted = Set(forms.map(\.kind))
            let events = await DynamoDBLive.events(until: { events in
                Set(events.filter { $0.name == "awsRequest" && $0.text("action") == "GetItem" && $0.text("table") == table }.compactMap { $0.text("hostKind") })
                    == wanted
            })
            for form in forms {
                #expect(events.contains { $0.name == "proxyConnect" && $0.text("host") == "\(form.host):443" && $0.flag("allowed") == true }, "\(form.kind)")
                #expect(events.contains {
                    $0.name == "awsRequest" && $0.text("action") == "GetItem" && $0.text("table") == table && $0.text("host") == form.host
                        && $0.text("hostKind") == form.kind && $0.number("status") == 200
                }, "\(form.kind)")
            }

            let partitions = ["us-gov-west-1": "dynamodb.us-gov-west-1.amazonaws.com", "cn-north-1": "dynamodb.cn-north-1.amazonaws.com.cn"]
            for (other, _) in partitions {
                let session = try await Self.connect(try Self.configured(DynamoDBProfile(deployment: .aws, region: other)))
                defer { session.client.transport.close() }
                let listed = try await session.client.send(DynamoDBListTablesRequest())
                #expect(!listed.tableNames.contains(table), "\(other)")
            }
            let lists = await DynamoDBLive.events(until: { events in
                Set(events.filter { $0.name == "awsRequest" && $0.text("action") == "ListTables" && partitions.values.contains($0.text("host") ?? "") }
                    .compactMap { $0.text("region") }) == Set(partitions.keys)
            })
            for (other, host) in partitions {
                #expect(lists.contains { $0.name == "proxyConnect" && $0.text("host") == "\(host):443" && $0.flag("allowed") == true }, "\(other)")
                #expect(lists.contains { $0.name == "awsRequest" && $0.text("host") == host && $0.text("region") == other && $0.number("status") == 200 },
                        "\(other)")
            }
            _ = try await Support.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: keys)
        }
    }

    @Test("The proxy refuses a CONNECT to a name that isn't AWS's with 403, and a connection that doesn't trust the run's CA fails its TLS check by the VPC endpoint's name instead of sending anything: catches a proxy that would carry requests anywhere, or a client that takes a certificate it shouldn't")
    func refusals() async throws {
        try await AWSTestHooks.exclusive {
            guard try await Self.proxyCarries(try Self.configured(Self.vpcProfile)) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy")
                return
            }
            // A reserved name no DNS answers for: refused by the proxy, which the system's loader reports as a lost connection.
            let elsewhere = try Self.configured(DynamoDBProfile(deployment: .customEndpoint, region: DynamoDBLive.region,
                                                               endpointURL: "https://dynamodb.puggledb.test"))
            let session = try await Self.connect(elsewhere)
            do {
                _ = try await session.client.send(DynamoDBListTablesRequest())
                Issue.record("The proxy carried a CONNECT to a name that isn't AWS's")
            } catch let error as DynamoDBError {
                #expect(error.code.hasSuffix("Unreachable") || error.code.hasSuffix("ConnectionLost"), "\(error)")
            }
            session.client.transport.close()
            let refused = await Self.connects("dynamodb.puggledb.test:443", in: { DynamoDBLive.events() })
            #expect(refused.contains { $0.flag("allowed") == false })

            let before = DynamoDBLive.events().filter { $0.name == "awsRequest" && $0.text("host") == Self.vpcEndpoint }.count
            let untrusting = try await Self.connect(try Self.configured(Self.vpcProfile, trustsCA: false))
            do {
                _ = try await untrusting.client.send(DynamoDBListTablesRequest())
                Issue.record("A connection that doesn't trust the run's CA took its certificate")
            } catch let error as DynamoDBError {
                #expect(error.code.hasSuffix("Unreachable") && error.message.contains(Self.vpcEndpoint), "\(error)")
            }
            untrusting.client.transport.close()
            try await Task.sleep(for: .milliseconds(300))
            #expect(DynamoDBLive.events().filter { $0.name == "awsRequest" && $0.text("host") == Self.vpcEndpoint }.count == before)
        }
    }

    @Test("Fault rules on the run's stand-in, matched to one table, reach a connection as AWS's failures would: a throttled read is tried again and succeeds, an InternalServerError on a write is a server fault the client doesn't repeat, a damaged checksum is caught and the read tried again, a dropped connection is tried again, and expired keys are fetched again; each rule acts once and is a fault event: catches the client's retries and checks going untried until the account round")
    func faults() async throws {
        try await AWSTestHooks.exclusive {
            let keys = try #require(DynamoDBLive.credentials)
            guard try await Self.proxyCarries(try Self.configured(Self.vpcProfile)) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy")
                return
            }
            let table = try await DynamoDBLive.makeTable("faults", credentials: keys)
            let ids = ["read", "write", "damage", "drop", "expire"].map { "\($0)-\(table)" }
            let rules = """
                [{"id":"\(ids[0])","match":{"operation":"GetItem","table":"\(table)"},"count":1,"action":"throttle"},
                 {"id":"\(ids[1])","match":{"operation":"PutItem","table":"\(table)"},"after":1,"count":1,"action":"error"},
                 {"id":"\(ids[2])","match":{"operation":"Query","table":"\(table)"},"count":1,"action":"crc"},
                 {"id":"\(ids[3])","match":{"operation":"Scan","table":"\(table)"},"count":1,"action":"drop"},
                 {"id":"\(ids[4])","match":{"operation":"DescribeTable","table":"\(table)"},"count":1,"action":"expire"}]
                """
            let control = try #require(DynamoDBLive.controlURL)
            let token = try #require(DynamoDBLive.controlToken)
            // The rules, and taking them away, are this test's table's alone: other suites' rules stay.
            var request = URLRequest(url: try #require(URL(string: control + "/faults?table=" + table)))
            request.httpMethod = "POST"
            request.setValue(token, forHTTPHeaderField: "X-PuggleDB-Control")
            request.httpBody = Data(rules.utf8)
            #expect(try await Support.transfer(request).status == 200)
            do {
                var profile = try Self.configured(DynamoDBProfile(deployment: .aws, region: DynamoDBLive.region))
                profile.maxAttempts = 3
                let session = try await Self.connect(profile)
                defer { session.client.transport.close() }
                let client = session.client
                let item: DynamoDBItem = ["pk": .string("a"), "n": .number(DynamoDBNumber(1))]
                _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: item))
                #expect(try await client.send(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("a")], consistentRead: true)).item == item)
                do {
                    _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("b")]))
                    Issue.record("The InternalServerError didn't reach the client")
                } catch let error as DynamoDBError {
                    #expect(error.code == "InternalServerError" && error.isServerFault && error.status == 500, "\(error)")
                }
                let options = DynamoDBReadOptions(expressionAttributes: DynamoDBExpressionAttributes(values: [":a": .string("a")]))
                #expect(try await client.send(DynamoDBQueryRequest(tableName: table, keyConditionExpression: "pk = :a", options: options)).items == [item])
                #expect(try await client.send(DynamoDBScanRequest(tableName: table)).items.count == 1)
                #expect(try await client.send(DynamoDBDescribeTableRequest(tableName: table)).tableName == table)
                let events = await DynamoDBLive.events(until: { events in Set(events.filter { $0.name == "fault" }.compactMap { $0.text("id") }).isSuperset(of: ids) })
                for id in ids {
                    #expect(events.filter { $0.name == "fault" && $0.text("id") == id }.count == 1, "\(id)")
                }
            } catch {
                request.httpMethod = "DELETE"
                request.httpBody = nil
                _ = try? await Support.transfer(request)
                throw error
            }
            request.httpMethod = "DELETE"
            request.httpBody = nil
            #expect(try await Support.transfer(request).status == 200)
            _ = try await Support.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: keys)
        }
    }

    @Test("A stand-in whose proxy asks for a user and password lets a connection with them through and refuses one with the wrong password with 407: catches the client not answering a proxy's sign-in, or the proxy taking a CONNECT it should have refused")
    func proxySignIn() async throws {
        try await AWSTestHooks.exclusive {
            guard let standIn = try await DynamoDBLive.startStandIn({ $0.proxyCredentials = "puggle:hopscotch" }) else { return }
            do {
                let proxy = try #require(standIn.summary.proxyAddress)
                #expect(standIn.summary.proxyCredentials == "puggle:hopscotch")
                let events: () async -> [DynamoDBStandInEvent] = { standIn.events.recorded }
                let profile = try Self.configured(Self.vpcProfile, proxy: proxy, username: "puggle")
                #expect(try await Self.proxyCarries(profile, proxyPassword: "hopscotch", events: events))

                let wrong = try await Self.connect(profile, proxyPassword: "leapfrog")
                do {
                    _ = try await wrong.client.send(DynamoDBListTablesRequest())
                    Issue.record("The proxy took the wrong password")
                } catch let error as DynamoDBError {
                    #expect(error.code.hasSuffix("Unreachable"), "\(error)")
                }
                wrong.client.transport.close()
                let refused = await Self.connects("\(Self.vpcEndpoint):443", count: 2, in: events)
                #expect(refused.contains { $0.flag("allowed") == false })
            } catch {
                await standIn.stop()
                throw error
            }
            await standIn.stop()
        }
    }
}
