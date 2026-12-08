@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Every service a DynamoDB connection's areas call, by AWS's own names, along each way a connection reaches AWS other
/// than straight there: the stand-in's HTTPS proxy, an SSH tunnel, and a custom endpoint (which takes DynamoDB's
/// requests while the other services keep their regional names). One request to each of DynamoDB, DynamoDB Streams,
/// Application Auto Scaling, CloudWatch, AWS KMS, Kinesis Data Streams, DAX's management API and Amazon S3, signed
/// with a role's keys from AWS STS where the run has a role, and IAM Identity Center's sign-in where the run has it.
///
/// Nothing leaves the Mac: the proxy tunnels only AWS's names into the stand-in's TLS listener, and the SSH tunnel is an
/// in-process SSH server whose only way on is that listener. Each test first sends a request by a VPC endpoint's name,
/// which no DNS knows, and goes on only once that came through the way under test. Each holds the AWS test hooks alone
/// and cleared (`AWSTestHooks.exclusive`), as the TLS suite does, and reads only the events recorded after it started.
@Suite("Live: every service a DynamoDB connection calls, through a proxy, an SSH tunnel and a custom endpoint",
       .enabled(if: DynamoDBLive.isAvailable && DynamoDBLive.proxyAddress != nil && DynamoDBLive.tlsAddress != nil), .serialized,
       .timeLimit(.minutes(3)))
struct DynamoDBEveryServiceLiveTests {
    typealias TLS = DynamoDBStandInTLSLiveTests

    /// A request the stand-in should have recorded: its service (the signature's scope), action and host.
    struct Call: CustomStringConvertible, Sendable {
        var label: String
        var service: String
        var action: String?
        var hosts: Set<String>

        var description: String { "\(label) (\(service) \(action ?? "") at \(hosts.sorted().joined(separator: " or ")))" }

        func matches(_ event: DynamoDBStandInEvent) -> Bool {
            event.name == "awsRequest" && event.text("service") == service && (action == nil || event.text("action") == action)
                && hosts.contains(event.text("host")?.lowercased() ?? "") && event.number("status") == 200
        }
    }

    /// The run's Amazon S3 location, when it has one.
    static var s3Location: DynamoDBS3Location? { DynamoDBLive.s3Location.flatMap(DynamoDBS3Location.init) }

    /// The calls `everyService` makes on a connection in `region` whose DynamoDB requests go to `dynamoDB`, and AWS
    /// STS's when it takes on a role.
    static func calls(region: String, dynamoDB: String, takesRole: Bool) -> [Call] {
        var calls = [
            Call(label: "DynamoDB", service: "dynamodb", action: "ListTables", hosts: [dynamoDB]),
            Call(label: "DynamoDB Streams", service: "dynamodb", action: "ListStreams", hosts: ["streams.dynamodb.\(region).amazonaws.com"]),
            Call(label: "Application Auto Scaling", service: "application-autoscaling", action: "DescribeScalableTargets",
                 hosts: ["application-autoscaling.\(region).amazonaws.com"]),
            Call(label: "CloudWatch", service: "monitoring", action: "ListMetrics", hosts: ["monitoring.\(region).amazonaws.com"]),
            Call(label: "AWS KMS", service: "kms", action: "ListAliases", hosts: ["kms.\(region).amazonaws.com"]),
            Call(label: "Kinesis Data Streams", service: "kinesis", action: "ListStreams", hosts: ["kinesis.\(region).amazonaws.com"]),
            Call(label: "DAX", service: "dax", action: "DescribeClusters", hosts: ["dax.\(region).amazonaws.com"]),
        ]
        if let location = s3Location {
            let regional = "s3.\(region).amazonaws.com"
            calls.append(Call(label: "Amazon S3", service: "s3", action: nil,
                              hosts: [DynamoDBS3Reader.isVirtualHostable(location.bucket) ? location.bucket + "." + regional : regional]))
        }
        if takesRole {
            calls.append(Call(label: "AWS STS", service: "sts", action: "AssumeRole", hosts: ["sts.\(region).amazonaws.com", "sts.amazonaws.com"]))
        }
        return calls
    }

    /// One request to each service with `session`'s client, as the areas send them.
    static func everyService(_ session: DynamoDBSession) async throws {
        let client = session.client
        _ = try await client.send(DynamoDBListTablesRequest())
        _ = try await client.send(DynamoDBListStreamsRequest())
        _ = try await client.send(DynamoDBDescribeScalableTargetsRequest(resourceIDs: ["table/puggledb-every-service"]))
        _ = try await client.send(DynamoDBListMetricsRequest())
        _ = try await client.send(DynamoDBListKMSAliasesRequest())
        _ = try await client.send(DynamoDBListKinesisStreamsRequest())
        _ = try await client.send(DAXDescribeClustersRequest())
        if let location = s3Location { _ = try await DynamoDBS3Reader(client: client).list(location, maxKeys: 1) }
    }

    /// The events recorded after the first `start`, once every one of `calls` is among them (at most five seconds).
    static func recorded(_ calls: [Call], after start: Int) async -> [DynamoDBStandInEvent] {
        Array(await DynamoDBLive.events(until: { events in
            let new = events.dropFirst(start)
            return calls.allSatisfy { call in new.contains(where: call.matches) }
        }).dropFirst(start))
    }

    /// `profile` signing with the account's access key, or taking on the run's role with it when `role`, with the run's
    /// CA trusted, each request tried once.
    static func configured(_ profile: DynamoDBProfile, role: Bool = false) throws -> DynamoDBProfile {
        let keys = try #require(DynamoDBLive.credentials)
        var profile = profile
        let assumed = role ? DynamoDBLive.roleARN.map { AWSAssumeRoleSettings(roleARN: $0) } : nil
        profile.aws = AWSConnectionSettings(keys: .accessKey(accessKeyID: keys.accessKeyID), assumeRole: assumed)
        let pem = try String(contentsOfFile: try #require(DynamoDBLive.caPath), encoding: .utf8)
        profile.tls = TLSSettings(caCertificate: CACertificate(fileName: "dynamodb-standin-ca.pem", pem: pem))
        profile.maxAttempts = 1
        profile.requestTimeoutSeconds = 20
        return profile
    }

    /// `configured(profile)` going through the stand-in's proxy.
    static func proxied(_ profile: DynamoDBProfile, role: Bool = false) throws -> DynamoDBProfile {
        let port = try #require(DynamoDBLive.proxyAddress?.split(separator: ":").last.flatMap { Int($0) })
        var profile = try configured(profile, role: role)
        profile.proxy = ProxySettings(kind: .httpConnect, host: "127.0.0.1", port: port)
        return profile
    }

    /// Whether `host` is one of AWS's names, which the SSH server takes on to the stand-in's TLS listener.
    static func isAWSName(_ host: String) -> Bool {
        let host = host.lowercased()
        return host.hasSuffix(".amazonaws.com") || host.hasSuffix(".api.aws") || host.hasSuffix(".amazonaws.com.cn")
    }

    /// Runs `body` with a connector whose SSH tunnels go to in-process SSH servers that take AWS's names on port 443 to
    /// the stand-in's TLS listener and refuse every other target, and the targets they were asked for.
    static func withTunnel<T: Sendable>(_ body: (DynamoDBConnector, ConnectionSecrets, @escaping @Sendable () async -> [String]) async throws -> T)
        async throws -> T {
        let tlsPort = try #require(DynamoDBLive.tlsAddress?.split(separator: ":").last.flatMap { UInt16($0) })
        let servers = LockedValue<[TestSSHServer]>([])
        var behavior = SSHHarness.behavior()
        behavior.targets = { host, port in port == 443 && Self.isAWSName(host) ? PGBridgeTarget(port: tlsPort) : nil }
        let configured = behavior
        var connector = DynamoDBConnector(sshHostKeys: RecordingHostKeyVerifier())
        connector.sshOptions.openStream = { _, _, _, _ in
            let (server, stream) = TestSSHServer.start(configured)
            servers.withLock { $0.append(server) }
            return stream
        }
        let keys = try #require(DynamoDBLive.credentials)
        var secrets = ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey)
        secrets.sshPassword = SSHHarness.password
        let opened: @Sendable () async -> [String] = {
            var targets: [String] = []
            for server in servers.value { targets += await server.openedTargets }
            return targets
        }
        return try await body(connector, secrets, opened)
    }

    /// `configured(profile)` going through an SSH tunnel to a bastion.
    static func tunneled(_ profile: DynamoDBProfile, role: Bool = false) throws -> DynamoDBProfile {
        var profile = try configured(profile, role: role)
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        return profile
    }

    /// The account's secret.
    static var secrets: ConnectionSecrets { ConnectionSecrets(awsSecretAccessKey: DynamoDBLive.credentials?.secretAccessKey) }

    /// Opens a session on `profile` with `connector`, runs `body` with it and closes it.
    static func withSession<T: Sendable>(_ profile: DynamoDBProfile, connector: DynamoDBConnector = DynamoDBConnector(), secrets: ConnectionSecrets = secrets,
                                         interaction: (any DynamoDBSignInInteraction)? = nil, _ body: (DynamoDBSession) async throws -> T)
        async throws -> T {
        let session = try await connector.connect(profile: profile, secrets: secrets, interaction: interaction)
        do {
            let result = try await body(session)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    @Test("Through the stand-in's proxy, with the run's CA, a connection in the run's region reaches every service the areas call by its regional name: DynamoDB, DynamoDB Streams, Application Auto Scaling, CloudWatch, AWS KMS, Kinesis Data Streams, DAX and Amazon S3, with its role's keys from AWS STS by the same way: each a CONNECT to that name on 443 and a request the stand-in took: catches a service whose requests go around the connection's proxy, or sign-ins that do")
    func proxy() async throws {
        try await AWSTestHooks.exclusive {
            guard try await TLS.proxyCarries(try TLS.configured(TLS.vpcProfile)) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy; no request names a real AWS host")
                return
            }
            let region = DynamoDBLive.region
            let takesRole = DynamoDBLive.roleARN != nil
            let start = DynamoDBLive.events().count
            try await Self.withSession(try Self.proxied(DynamoDBProfile(deployment: .aws, region: region), role: takesRole)) { session in
                try await Self.everyService(session)
            }
            let calls = Self.calls(region: region, dynamoDB: "dynamodb.\(region).amazonaws.com", takesRole: takesRole)
            let events = await Self.recorded(calls, after: start)
            for call in calls {
                #expect(events.contains(where: call.matches), "\(call)")
                #expect(events.contains { $0.name == "proxyConnect" && call.hosts.contains(($0.text("host") ?? "").replacingOccurrences(of: ":443", with: ""))
                    && $0.flag("allowed") == true }, "\(call)")
            }
        }
    }

    @Test("A custom endpoint takes DynamoDB's requests while DynamoDB Streams and every other service keep their regional names, all through the connection's proxy: catches the custom endpoint sent another service's requests, or those requests leaving the proxy")
    func customEndpoint() async throws {
        try await AWSTestHooks.exclusive {
            guard try await TLS.proxyCarries(try TLS.configured(TLS.vpcProfile)) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy; no request names a real AWS host")
                return
            }
            let region = DynamoDBLive.region
            let start = DynamoDBLive.events().count
            let profile = DynamoDBProfile(deployment: .customEndpoint, region: region, endpointURL: "https://\(TLS.vpcEndpoint)")
            try await Self.withSession(try Self.proxied(profile)) { session in
                try await Self.everyService(session)
            }
            let calls = Self.calls(region: region, dynamoDB: TLS.vpcEndpoint, takesRole: false)
            let events = await Self.recorded(calls, after: start)
            for call in calls {
                #expect(events.contains(where: call.matches), "\(call)")
            }
            // Only DynamoDB's own requests went to the endpoint.
            let atEndpoint = events.filter { $0.name == "awsRequest" && $0.text("host") == TLS.vpcEndpoint }
            #expect(atEndpoint.allSatisfy { $0.text("service") == "dynamodb" && $0.text("action") != "ListStreams" }, "\(atEndpoint)")
        }
    }

    @Test("Through an SSH tunnel, a connection in the run's region reaches every service the areas call by its regional name, with its role's keys from AWS STS by the same tunnel: the SSH server is asked for each name on 443 and the stand-in takes each request: catches a service, or a sign-in, that goes around the tunnel")
    func sshTunnel() async throws {
        try await AWSTestHooks.exclusive {
            try await Self.withTunnel { connector, secrets, opened in
                _ = try await Self.withSession(try Self.tunneled(TLS.vpcProfile), connector: connector, secrets: secrets) { session in
                    try await session.client.send(DynamoDBListTablesRequest()).tableNames
                }
                guard await opened().contains("\(TLS.vpcEndpoint):443") else {
                    Issue.record("The VPC endpoint's request didn't go through the SSH tunnel; no request names a real AWS host")
                    return
                }
                let region = DynamoDBLive.region
                let takesRole = DynamoDBLive.roleARN != nil
                let start = DynamoDBLive.events().count
                try await Self.withSession(try Self.tunneled(DynamoDBProfile(deployment: .aws, region: region), role: takesRole), connector: connector,
                                           secrets: secrets) { session in
                    try await Self.everyService(session)
                }
                let calls = Self.calls(region: region, dynamoDB: "dynamodb.\(region).amazonaws.com", takesRole: takesRole)
                let events = await Self.recorded(calls, after: start)
                let targets = await opened()
                for call in calls {
                    #expect(events.contains(where: call.matches), "\(call)")
                    #expect(call.hosts.contains { targets.contains("\($0):443") }, "\(call): \(targets)")
                }
                #expect(targets.allSatisfy { $0.hasSuffix(":443") && Self.isAWSName(String($0.dropLast(4))) }, "\(targets)")
            }
        }
    }

    @Test("IAM Identity Center's kept sign-in renews through the connection's proxy: the refresh token's CreateToken and the portal's requests go to their regional names by the proxy, never the browser, and the role's keys reach DynamoDB: catches IAM Identity Center's requests going around the proxy")
    func identityCenterThroughProxy() async throws {
        guard DynamoDBLive.hasSignIn, let account = DynamoDBLive.account, let roleName = DynamoDBLive.identityCenterRole,
              DynamoDBLive.identityCenterIssuer != nil else { return }
        let choose: @Sendable ([AWSIdentityCenterAssignment]) -> AWSIdentityCenterAssignment? = { offered in
            offered.first { $0.accountID == account && $0.roleName == roleName }
        }
        let center = try DynamoDBSignInLiveTests.identityCenter()
        let region = DynamoDBLive.region
        var profile = DynamoDBProfile(name: "Every service", deployment: .aws, region: region)
        profile.aws = AWSConnectionSettings(keys: .identityCenter(center))
        // The first sign-in, in the browser, with AWS's names sent to the stand-in as the sign-in suite sends them.
        let grant = try await DynamoDBSignInLiveTests.withStandIn {
            let person = DynamoDBSignInLiveTests.person(chooseAssignment: choose)
            _ = try await DynamoDBSignInLiveTests.tables(profile, person: person)
            return try #require(person.kept.last?.token, "\(person.kept)")
        }
        DynamoDBSignInMemory.forget(profile.id)
        try await AWSTestHooks.exclusive {
            guard try await TLS.proxyCarries(try TLS.configured(TLS.vpcProfile)) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy; no request names a real AWS host")
                return
            }
            let start = DynamoDBLive.events().count
            // A browser that opens nothing: the kept token must do.
            let person = DynamoDBSignInTestPerson(browser: { url in throw DatabaseError.configuration(message: "The browser was asked for \(url).") },
                                                  chooseAssignment: choose)
            var proxied = try Self.proxied(profile)
            proxied.aws = profile.aws
            var secrets = ConnectionSecrets()
            secrets.oauthRefreshToken = grant
            _ = try await Self.withSession(proxied, secrets: secrets, interaction: person) { session in
                try await session.client.send(DynamoDBListTablesRequest()).tableNames
            }
            #expect(person.opened.isEmpty)
            let centerRegion = try #require(DynamoDBLive.identityCenterRegion)
            let calls = [
                Call(label: "IAM Identity Center's OIDC service", service: "sso-oauth", action: "CreateToken", hosts: ["oidc.\(centerRegion).amazonaws.com"]),
                Call(label: "IAM Identity Center's portal", service: "portal.sso", action: "GetRoleCredentials",
                     hosts: ["portal.sso.\(centerRegion).amazonaws.com"]),
                Call(label: "DynamoDB", service: "dynamodb", action: "ListTables", hosts: ["dynamodb.\(region).amazonaws.com"]),
            ]
            let events = await Self.recorded(calls, after: start)
            for call in calls {
                #expect(events.contains(where: call.matches), "\(call)")
                #expect(events.contains { $0.name == "proxyConnect" && call.hosts.contains(($0.text("host") ?? "").replacingOccurrences(of: ":443", with: ""))
                    && $0.flag("allowed") == true }, "\(call)")
            }
        }
        DynamoDBSignInMemory.forget(profile.id)
    }
}
