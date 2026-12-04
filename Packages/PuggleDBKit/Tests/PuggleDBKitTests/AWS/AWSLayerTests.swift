import Foundation
import Testing
@testable import PuggleDBKit

/// The shared AWS layer: credentials, IAM database authentication tokens, regions, and the test hooks that keep tests
/// away from AWS.
@Suite("AWS shared layer", .timeLimit(.minutes(1)))
struct AWSLayerTests {
    static let clusterHost = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"

    // MARK: IAM tokens

    @Test("An IAM token for a MySQL endpoint is the connect URL presigned for rds-db at host:3306, as AWS checks it: catches a wrong scope, port or parameter order")
    func mySQLToken() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let credentials = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")
        let token = RDSAuthToken.make(host: Self.clusterHost, port: 3306, user: "jane_iam", region: "us-east-1", credentials: credentials, date: date)
        #expect(token == Self.clusterHost + ":3306/?Action=connect&DBUser=jane_iam&X-Amz-Algorithm=AWS4-HMAC-SHA256"
            + "&X-Amz-Credential=AKIAPUGGLEDBTEST0001%2F20261201%2Fus-east-1%2Frds-db%2Faws4_request&X-Amz-Date=20261201T120000Z&X-Amz-Expires=900"
            + "&X-Amz-SignedHeaders=host&X-Amz-Signature=00c7ee9f86fe26103ed26cc1eb8b47daf7f5f7d0e69b8fbce1cb127c33cb2a89")
        #expect(!token.contains("https://"))
    }

    @Test("Temporary credentials sign their session token into the IAM token, percent-encoded: catches a token AWS refuses for its session")
    func temporaryToken() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let credentials = AWSCredentials(accessKeyID: "ASIAPUGGLEDBTEST0002", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001",
                                         sessionToken: "IQoJb3JpZ2luX2VjE+/pug==")
        let token = RDSAuthToken.make(host: Self.clusterHost, port: 3306, user: "jane_iam", region: "us-east-1", credentials: credentials, date: date)
        #expect(token.hasSuffix("&X-Amz-Security-Token=IQoJb3JpZ2luX2VjE%2B%2Fpug%3D%3D&X-Amz-SignedHeaders=host"
            + "&X-Amz-Signature=e895aaa700306fb7209f20ccb482b566ea6478961fc0c9460d18d5063cd623fd"))
    }

    @Test("PostgreSQL’s token is the shared one for the host in lower case, for any host and port: catches the two drifting apart")
    func postgresForwarder() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z"))
        let credentials = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", sessionToken: "token")
        for (host, port) in [("mydb.abc123xyz.us-west-2.rds.amazonaws.com", 5432), (Self.clusterHost, 3306), ("MyDB.ABC123xyz.US-West-2.rds.amazonaws.com", 5432)] {
            #expect(PGRDSAuthToken.make(host: host, port: port, user: "alice", region: "us-west-2", credentials: credentials, date: date)
                == RDSAuthToken.make(host: host.lowercased(), port: port, user: "alice", region: "us-west-2", credentials: credentials, date: date))
            #expect(PGRDSAuthToken.region(forHost: host) == RDSAuthToken.region(fromHost: host))
        }
        #expect(PGRDSAuthToken.service == "rds-db" && PGRDSAuthToken.lifetimeSeconds == 900)
    }

    @Test("Every kind of Aurora endpoint names its region, in any case and in China: catches a reader or custom endpoint signed for us-east-1")
    func regionFromHost() {
        #expect(RDSAuthToken.region(fromHost: Self.clusterHost) == "us-east-1")
        #expect(RDSAuthToken.region(fromHost: "puggledb-test.cluster-ro-c0ffee123abc.eu-central-1.rds.amazonaws.com") == "eu-central-1")
        #expect(RDSAuthToken.region(fromHost: "puggledb-analytics.cluster-custom-c0ffee123abc.ap-southeast-2.rds.amazonaws.com") == "ap-southeast-2")
        #expect(RDSAuthToken.region(fromHost: "PUGGLEDB-TEST-INSTANCE-1.C0FFEE123ABC.US-WEST-2.RDS.AMAZONAWS.COM") == "us-west-2")
        #expect(RDSAuthToken.region(fromHost: "db.cluster-xyz.cn-northwest-1.rds.amazonaws.com.cn") == "cn-northwest-1")
        #expect(RDSAuthToken.region(fromHost: "db.example.com") == nil)
        #expect(RDSAuthToken.region(fromHost: "127.0.0.1") == nil)
    }

    // MARK: Credentials

    @Test("Credentials come from AWS’s three environment variables, and only with both key parts: catches a half-set environment signing with an empty secret")
    func environmentCredentials() {
        let full = AWSCredentials.fromEnvironment(["AWS_ACCESS_KEY_ID": "AKIAPUGGLEDBTEST0001", "AWS_SECRET_ACCESS_KEY": "secret", "AWS_SESSION_TOKEN": "token"])
        #expect(full == AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "secret", sessionToken: "token"))
        #expect(AWSCredentials.fromEnvironment(["AWS_ACCESS_KEY_ID": "AKIA", "AWS_SECRET_ACCESS_KEY": "secret", "AWS_SESSION_TOKEN": ""])?.sessionToken == nil)
        #expect(AWSCredentials.fromEnvironment(["AWS_ACCESS_KEY_ID": "AKIA"]) == nil)
        #expect(AWSCredentials.fromEnvironment(["AWS_ACCESS_KEY_ID": "", "AWS_SECRET_ACCESS_KEY": "secret"]) == nil)
        #expect(AWSCredentials.fromEnvironment([:]) == nil)
    }

    @Test("Printing, reflecting or dumping credentials never shows the secret key or session token: catches a secret in a log")
    func credentialsRedaction() {
        let credentials = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "zebra/secret+key", sessionToken: "tango-token")
        var dumped = ""
        dump(credentials, to: &dumped)
        for text in [String(describing: credentials), String(reflecting: credentials), "\(credentials)", dumped] {
            #expect(!text.contains("zebra") && !text.contains("tango") && !text.contains("PUGGLEDB"))
        }
        #expect(credentials.shortAccessKeyID == "AKIA…")
    }

    // MARK: Regions and endpoints

    @Test("The commercial regions are AWS’s 34, listed once each, the United States first, and any code typed in gets a region: catches a region newer than the list refused, or a code AWS doesn’t list as a region offered")
    func regions() {
        let codes = AWSRegion.commercial.map(\.code)
        #expect(Set(codes).count == codes.count)
        #expect(codes.prefix(4) == ["us-east-1", "us-east-2", "us-west-1", "us-west-2"])
        let others = AWSRegion.commercial.dropFirst(4).map(\.name)
        #expect(others == others.sorted(), "After the United States, the menu is in name order.")
        // Amazon RDS’s bundle has roots for me-west-1 and sa-west-1, but AWS’s list of regions (34 on 2026-12-03) doesn’t
        // have them: the menu doesn’t offer them, and a code typed in is still used as it is.
        #expect(codes.count == 34 && !codes.contains("me-west-1") && !codes.contains("sa-west-1"))
        #expect(AWSRegion.named("me-west-1").title == "me-west-1" && AWSRegion.named("sa-west-1").title == "sa-west-1")
        #expect(AWSRegion.commercial.allSatisfy { $0.name != $0.code && !$0.isChina && $0.domain == "amazonaws.com" })
        #expect(AWSRegion.named(" EU-Central-1 ") == AWSRegion(code: "eu-central-1", name: "Europe (Frankfurt)"))
        #expect(AWSRegion.named("xx-future-9") == AWSRegion(code: "xx-future-9", name: "xx-future-9"))
        #expect(AWSRegion.named("xx-future-9").title == "xx-future-9" && AWSRegion.named("us-east-1").title == "US East (N. Virginia) — us-east-1")
        #expect(AWSRegion.named("cn-north-1").domain == "amazonaws.com.cn" && AWSRegion.named("cn-north-1").name == "China (Beijing)")
    }

    @Test("Requests go to the service’s endpoint in the region, under .com.cn in China, and the host is always a host: catches a typed region breaking the URL")
    func serviceEndpoints() async throws {
        try await AWSTestHooks.exclusive {
            #expect(AWSServiceEndpoints.url(service: "rds", region: "us-east-1").absoluteString == "https://rds.us-east-1.amazonaws.com")
            #expect(AWSServiceEndpoints.url(service: "secretsmanager", region: "cn-north-1").absoluteString == "https://secretsmanager.cn-north-1.amazonaws.com.cn")
            #expect(AWSServiceEndpoints.realHost(service: "rds", region: " us-east-1/../x ") == "rds.us-east-1x.amazonaws.com")
        }
    }

    @Test("The endpoint override takes every request while it’s set, and the real host stays what’s signed: catches a test reaching AWS or a signature for 127.0.0.1")
    func endpointOverride() async throws {
        let standIn = try #require(URL(string: "http://127.0.0.1:41234"))
        try await AWSTestHooks.withOverrides(aws: standIn) {
            #expect(AWSServiceEndpoints.override == standIn)
            #expect(AWSServiceEndpoints.url(service: "rds", region: "us-east-1") == standIn)
            #expect(AWSServiceEndpoints.url(service: "secretsmanager", region: "eu-west-1") == standIn)
            #expect(AWSServiceEndpoints.realURL(service: "rds", region: "us-east-1").host == "rds.us-east-1.amazonaws.com")
        }
        try await AWSTestHooks.exclusive {
            #expect(AWSServiceEndpoints.override == nil)
        }
    }

    // MARK: Host overrides

    @Test("Mapped names go to their local address in any case, and a port of 0 keeps the connection’s: catches a fake endpoint missed for its capital letters")
    func hostMap() async throws {
        let hosts: [String: (host: String, port: Int)] = [
            Self.clusterHost: ("127.0.0.1", 50001),
            "puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com.": ("127.0.0.1", 0),
        ]
        try await AWSTestHooks.withOverrides(hosts: hosts) {
            #expect(NetworkHostOverrides.isActive)
            let writer = NetworkHostOverrides.lookup(Self.clusterHost.uppercased() + ".", port: 3306)
            #expect(writer?.host == "127.0.0.1" && writer?.port == 50001)
            let instance = NetworkHostOverrides.lookup("puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com", port: 3306)
            #expect(instance?.host == "127.0.0.1" && instance?.port == 3306)
            #expect(NetworkHostOverrides.lookup("localhost", port: 3306) == nil)
            #expect(NetworkHostOverrides.refusal(for: Self.clusterHost) == nil)
        }
    }

    @Test("While a map is set, unmapped AWS names are refused with a sentence and other names pass: catches a test connecting to real AWS")
    func refusals() async throws {
        try await AWSTestHooks.withOverrides(hosts: [Self.clusterHost: ("127.0.0.1", 50001)]) {
            for name in ["puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com", "rds.us-east-1.amazonaws.com",
                         "db.cluster-xyz.cn-north-1.rds.amazonaws.com.cn", "rds.us-east-1.api.aws", "AMAZONAWS.COM"] {
                let refusal = NetworkHostOverrides.refusal(for: name)
                #expect(refusal?.contains(name) == true && refusal?.hasSuffix(".") == true, "\(name)")
            }
            for name in ["127.0.0.1", "localhost", "db.example.com", "amazonaws.com.example.org", "notamazonaws.com"] {
                #expect(NetworkHostOverrides.refusal(for: name) == nil, "\(name)")
            }
        }
    }

    @Test("Without a map nothing is looked up or refused: catches the hook changing where release builds connect")
    func noMap() async throws {
        try await AWSTestHooks.exclusive {
            #expect(!NetworkHostOverrides.isActive)
            #expect(NetworkHostOverrides.lookup(Self.clusterHost, port: 3306) == nil)
            #expect(NetworkHostOverrides.refusal(for: Self.clusterHost) == nil)
        }
    }

    // MARK: Errors

    @Test("An AWS error is a sentence: PuggleDB’s own for the common codes, else AWS’s message, else its code: catches an empty alert")
    func serviceError() {
        #expect(AWSServiceError(code: "ExpiredToken", message: "The security token included in the request is expired", status: 400).errorDescription?
            .hasPrefix("The temporary AWS credentials have expired") == true)
        #expect(AWSServiceError(code: "SomethingNew", message: "The thing went sideways", status: 400).errorDescription
            == "AWS refused the request: The thing went sideways.")
        #expect(AWSServiceError(code: "SomethingNew", message: "", requestID: "abc", status: 400).errorDescription == "AWS refused the request (SomethingNew).")
    }
}
