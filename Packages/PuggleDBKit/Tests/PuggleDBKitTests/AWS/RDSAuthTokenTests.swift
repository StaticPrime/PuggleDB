import Foundation
import Testing
@testable import PuggleDBKit

/// IAM database authentication tokens for Aurora MySQL, checked against the format AWS documents (research §3) and
/// against tokens computed again by a second, independent Signature Version 4 in the test.
@Suite("AWS IAM tokens", .timeLimit(.minutes(1)))
struct RDSAuthTokenTests {
    static let writer = "puggledb-test.cluster-" + AuroraTestSupport.suffix
    static let amzDate = "20261201T120000Z"

    /// The token’s query parameters in order, values still encoded.
    static func parameters(_ token: String) -> [(name: String, value: String)] {
        guard let query = token.split(separator: "?", maxSplits: 1).last else { return [] }
        return query.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1)
            return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        }
    }

    @Test("A token is host:3306/? and the connect query in AWS’s order, signature last, with no scheme: catches a token AWS can’t parse")
    func format() {
        let token = RDSAuthToken.make(host: Self.writer, port: 3306, user: "jane_iam", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                      date: AuroraTestSupport.date)
        #expect(token.hasPrefix(Self.writer + ":3306/?Action=connect&") && !token.contains("://"))
        let parameters = Self.parameters(token)
        #expect(parameters.map(\.name) == ["Action", "DBUser", "X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date", "X-Amz-Expires", "X-Amz-SignedHeaders",
                                           "X-Amz-Signature"])
        let values = Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.value) })
        #expect(values["Action"] == "connect" && values["DBUser"] == "jane_iam" && values["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256")
        #expect(values["X-Amz-Credential"] == "AKIAPUGGLEDBTEST0001%2F20261201%2Fus-east-1%2Frds-db%2Faws4_request")
        #expect(values["X-Amz-Date"] == Self.amzDate && values["X-Amz-Expires"] == "900" && values["X-Amz-SignedHeaders"] == "host")
        let signature = values["X-Amz-Signature"] ?? ""
        #expect(signature.count == 64 && signature.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test("Temporary credentials put the encoded session token between X-Amz-Expires and X-Amz-SignedHeaders, never cut: catches a session token AWS doesn’t see")
    func sessionTokenPlace() {
        let token = RDSAuthToken.make(host: Self.writer, port: 3306, user: "jane_iam", region: "us-east-1",
                                      credentials: AuroraTestSupport.temporaryCredentials, date: AuroraTestSupport.date)
        let names = Self.parameters(token).map(\.name)
        #expect(names == ["Action", "DBUser", "X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date", "X-Amz-Expires", "X-Amz-Security-Token",
                          "X-Amz-SignedHeaders", "X-Amz-Signature"])
        #expect(token.contains("&X-Amz-Security-Token=IQoJb3JpZ2luX2VjE%2B%2Fpug%3D%3Dtango&"))
        let long = AWSCredentials(accessKeyID: "ASIAPUGGLEDBTEST0003", secretAccessKey: "s", sessionToken: String(repeating: "Zx+/", count: 400))
        let longToken = RDSAuthToken.make(host: Self.writer, port: 3306, user: "jane_iam", region: "us-east-1", credentials: long, date: AuroraTestSupport.date)
        #expect(longToken.count > 3_200 && longToken.contains(String(repeating: "Zx%2B%2F", count: 400)))
    }

    @Test("Tokens match a second Signature Version 4 written from AWS’s description, for every kind of endpoint and key: catches the canonical request drifting")
    func matchesIndependentSignature() {
        let cases: [(host: String, port: Int, user: String, region: String, credentials: AWSCredentials)] = [
            (Self.writer, 3306, "jane_iam", "us-east-1", AuroraTestSupport.credentials),
            ("puggledb-test.cluster-ro-" + AuroraTestSupport.suffix, 3306, "jane_iam", "us-east-1", AuroraTestSupport.temporaryCredentials),
            ("puggledb-analytics.cluster-custom-c0ffee123abc.eu-central-1.rds.amazonaws.com", 3306, "report.reader+eu", "eu-central-1",
             AuroraTestSupport.credentials),
            ("puggledb-test-instance-2." + AuroraTestSupport.suffix, 3307, "ünïcode_user", "us-east-1", AuroraTestSupport.credentials),
            ("db.cluster-xyz.cn-north-1.rds.amazonaws.com.cn", 3306, "jane_iam", "cn-north-1", AuroraTestSupport.temporaryCredentials),
        ]
        for item in cases {
            let made = RDSAuthToken.make(host: item.host, port: item.port, user: item.user, region: item.region, credentials: item.credentials,
                                         date: AuroraTestSupport.date)
            let expected = IndependentSigV4.connectToken(host: item.host, port: item.port, user: item.user, region: item.region,
                                                         credentials: item.credentials, amzDate: Self.amzDate)
            #expect(made == expected, "\(item.host) as \(item.user)")
        }
    }

    @Test("The signed host:port is the one given, so the logical port 3306 and a local test port make different tokens: catches signing the mapped address")
    func signsGivenPort() {
        let logical = RDSAuthToken.make(host: Self.writer, port: 3306, user: "jane_iam", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                        date: AuroraTestSupport.date)
        let mapped = RDSAuthToken.make(host: Self.writer, port: 13380, user: "jane_iam", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                       date: AuroraTestSupport.date)
        #expect(logical != mapped && mapped.hasPrefix(Self.writer + ":13380/?"))
        #expect(RDSAuthToken.region(fromHost: Self.writer) == "us-east-1")
    }

    @Test("A token made a second later differs only in its date and signature: catches a token that ignores the time it’s made")
    func dependsOnTime() {
        let first = RDSAuthToken.make(host: Self.writer, port: 3306, user: "jane_iam", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                      date: AuroraTestSupport.date)
        let second = RDSAuthToken.make(host: Self.writer, port: 3306, user: "jane_iam", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                       date: AuroraTestSupport.date.addingTimeInterval(1))
        let differing = zip(Self.parameters(first), Self.parameters(second)).filter { $0.0.value != $0.1.value }.map(\.0.name)
        #expect(differing == ["X-Amz-Date", "X-Amz-Signature"])
    }
}
