import Foundation
import PuggleDBKit

/// Checks an IAM database authentication token as Amazon RDS would, with the stand-in’s test keys: a SigV4-presigned
/// `connect` URL without its scheme, for the endpoint’s name with the logical port 3306 (never the local address the
/// connection really went to), for the user signing in, signed for `rds-db` in the stand-in’s region, and at most 15
/// minutes old.
struct StandInIAMTokenCheck: Sendable {
    let credentials: AWSCredentials
    let region: String

    /// How far ahead of the stand-in’s clock a token may be dated: AWS allows five minutes of clock skew.
    static let allowedSkew: TimeInterval = 300
    /// The port every token is signed for, whatever port the connection went to.
    static let logicalPort = "3306"

    init(credentials: AWSCredentials, region: String) {
        self.credentials = credentials
        self.region = region
    }

    /// What the check found.
    enum Outcome: Hashable, Sendable {
        case accepted
        /// Why the token was refused, in words for the stand-in’s events (the client only ever sees access denied).
        case refused(String)
    }

    /// Checks `token` for a sign-in to `endpoint` as `user` at `now`.
    func check(_ token: String, endpoint: String, user: String, now: Date = Date()) -> Outcome {
        guard let split = token.range(of: "/?") else { return .refused("it isn’t an IAM token (no “/?” after the host)") }
        let hostPort = String(token[..<split.lowerBound])
        guard let colon = hostPort.lastIndex(of: ":") else { return .refused("the token names no port (it’s for \(hostPort))") }
        let host = hostPort[..<colon]
        let port = hostPort[hostPort.index(after: colon)...]
        guard host.lowercased() == endpoint.lowercased(), port == Self.logicalPort else {
            return .refused("the token is for \(hostPort), not \(endpoint):\(Self.logicalPort)")
        }
        var items: [(name: String, value: String)] = []
        var signature: String?
        for pair in token[split.upperBound...].split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
            if name == "X-Amz-Signature" {
                signature = value
            } else {
                items.append((name, value))
            }
        }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let signature else { return .refused("the token has no signature") }
        guard value("Action") == "connect" else { return .refused("the token isn’t for the connect action") }
        guard let tokenUser = value("DBUser") else { return .refused("the token names no database user") }
        guard tokenUser == user else { return .refused("the token is for the database user \(tokenUser), not \(user)") }
        guard value("X-Amz-Algorithm") == "AWS4-HMAC-SHA256" else { return .refused("the token isn’t signed with AWS4-HMAC-SHA256") }
        guard value("X-Amz-SignedHeaders") == "host" else { return .refused("the token must sign only the host header") }
        guard value("X-Amz-Security-Token") == nil else {
            return .refused("the token was made with temporary credentials, which the stand-in’s test keys aren’t")
        }
        let scope = (value("X-Amz-Credential") ?? "").split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard scope.count == 5, scope[4] == "aws4_request" else { return .refused("the token’s credential scope can’t be read") }
        guard scope[0] == credentials.accessKeyID else { return .refused("the token is signed with the access key \(scope[0]), which isn’t the test key") }
        guard scope[2] == region else { return .refused("the token is signed for the region \(scope[2]), not \(region)") }
        guard scope[3] == RDSAuthToken.service else { return .refused("the token is signed for the service \(scope[3]), not \(RDSAuthToken.service)") }
        guard let stamp = value("X-Amz-Date"), let date = AWSRequestSignature.date(fromAMZDate: stamp) else {
            return .refused("the token’s date can’t be read")
        }
        guard stamp.hasPrefix(scope[1]) else { return .refused("the token’s date and its credential scope’s day differ") }
        guard let lifetime = Int(value("X-Amz-Expires") ?? ""), (1...RDSAuthToken.lifetimeSeconds).contains(lifetime) else {
            return .refused("the token must be good for 1 to \(RDSAuthToken.lifetimeSeconds) seconds")
        }
        if date.timeIntervalSince(now) > Self.allowedSkew { return .refused("the token is dated \(stamp), in the future") }
        if now.timeIntervalSince(date) > TimeInterval(lifetime) {
            return .refused("the token has expired: it was made at \(stamp) and was good for \(lifetime) seconds")
        }
        let authorization = AWSRequestSignature.authorization(method: "GET", path: "/", query: items, headers: [("host", hostPort)], body: Data(),
                                                              credentials: credentials, region: region, service: RDSAuthToken.service, date: date)
        let expected = authorization.components(separatedBy: "Signature=").last ?? ""
        guard StandInScramble.matches(Array(expected.utf8), Array(signature.lowercased().utf8)) else {
            return .refused("the token’s signature doesn’t match the test secret access key")
        }
        return .accepted
    }
}
