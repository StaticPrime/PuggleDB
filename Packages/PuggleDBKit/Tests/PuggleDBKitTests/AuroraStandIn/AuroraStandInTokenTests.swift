import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// The stand-in’s check of IAM database authentication tokens, as Aurora checks them.
@Suite("Aurora stand-in IAM tokens", .timeLimit(.minutes(1)))
struct AuroraStandInTokenTests {
    static let endpoint = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"
    static let keys = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")
    static let check = StandInIAMTokenCheck(credentials: keys, region: "us-east-1")
    /// 2026-12-01 12:00:00 UTC.
    static let made = Date(timeIntervalSince1970: 1_796_126_400)

    static func token(host: String = endpoint, port: Int = 3306, user: String = "jane_iam", region: String = "us-east-1", keys: AWSCredentials = keys,
                      date: Date = made) -> String {
        RDSAuthToken.make(host: host, port: port, user: user, region: region, credentials: keys, date: date)
    }

    static func reason(_ outcome: StandInIAMTokenCheck.Outcome) -> String {
        if case .refused(let reason) = outcome { return reason }
        return ""
    }

    @Test("A token for the endpoint’s name, port 3306 and the user, made with the test keys, is good for 15 minutes: catches the stand-in refusing what Aurora takes")
    func accepts() {
        #expect(Self.check.check(Self.token(), endpoint: Self.endpoint, user: "jane_iam", now: Self.made) == .accepted)
        #expect(Self.check.check(Self.token(), endpoint: Self.endpoint, user: "jane_iam", now: Self.made.addingTimeInterval(899)) == .accepted)
        // A clock a minute behind the client’s is within AWS’s skew.
        #expect(Self.check.check(Self.token(), endpoint: Self.endpoint, user: "jane_iam", now: Self.made.addingTimeInterval(-60)) == .accepted)
    }

    @Test("A token older than 15 minutes, or dated well in the future, is refused: catches an expired token passing as Aurora never lets it")
    func expired() {
        #expect(Self.reason(Self.check.check(Self.token(), endpoint: Self.endpoint, user: "jane_iam", now: Self.made.addingTimeInterval(901))).contains("expired"))
        #expect(Self.reason(Self.check.check(Self.token(), endpoint: Self.endpoint, user: "jane_iam", now: Self.made.addingTimeInterval(-600))).contains("future"))
    }

    @Test("A token signed for the local address or port the connection really went to is refused: catches a client signing for 127.0.0.1 behind a host map")
    func wrongHostOrPort() {
        let local = Self.reason(Self.check.check(Self.token(host: "127.0.0.1", port: 50123), endpoint: Self.endpoint, user: "jane_iam", now: Self.made))
        #expect(local.contains("127.0.0.1:50123"))
        let port = Self.reason(Self.check.check(Self.token(port: 13380), endpoint: Self.endpoint, user: "jane_iam", now: Self.made))
        #expect(port.contains(":13380"))
        let other = "puggledb-test-instance-1.c0ffee123abc.us-east-1.rds.amazonaws.com"
        #expect(Self.reason(Self.check.check(Self.token(host: other), endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains(other))
    }

    @Test("A token for another database user is refused: catches a token taken for whoever signs in")
    func wrongUser() {
        #expect(Self.reason(Self.check.check(Self.token(user: "admin"), endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("admin"))
    }

    @Test("A token signed with another secret key, another access key, another region or temporary keys is refused: catches a signature that isn’t checked")
    func wrongKeys() {
        let wrongSecret = AWSCredentials(accessKeyID: Self.keys.accessKeyID, secretAccessKey: "NotTheTestSecretAccessKey000000000000000")
        #expect(Self.reason(Self.check.check(Self.token(keys: wrongSecret), endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("signature"))
        let otherKey = AWSCredentials(accessKeyID: "AKIAOTHERKEY00000001", secretAccessKey: Self.keys.secretAccessKey)
        #expect(Self.reason(Self.check.check(Self.token(keys: otherKey), endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("AKIAOTHERKEY00000001"))
        #expect(Self.reason(Self.check.check(Self.token(region: "eu-west-1"), endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("eu-west-1"))
        let temporary = AWSCredentials(accessKeyID: Self.keys.accessKeyID, secretAccessKey: Self.keys.secretAccessKey, sessionToken: "session")
        #expect(Self.reason(Self.check.check(Self.token(keys: temporary), endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("temporary"))
    }

    @Test("A token changed after it was signed, or that isn’t a token at all, is refused: catches a check that reads the fields but not the signature")
    func tampered() {
        let token = Self.token()
        let stamp = AWSRequestSignature.amzDate(Self.made)
        let later = AWSRequestSignature.amzDate(Self.made.addingTimeInterval(1))
        let changed = token.replacingOccurrences(of: "X-Amz-Date=" + stamp, with: "X-Amz-Date=" + later)
        #expect(changed != token)
        #expect(Self.reason(Self.check.check(changed, endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("signature"))
        #expect(Self.reason(Self.check.check("hunter2", endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("isn’t an IAM token"))
        let unsigned = token.components(separatedBy: "&X-Amz-Signature=").first ?? token
        #expect(Self.reason(Self.check.check(unsigned, endpoint: Self.endpoint, user: "jane_iam", now: Self.made)).contains("no signature"))
    }
}
