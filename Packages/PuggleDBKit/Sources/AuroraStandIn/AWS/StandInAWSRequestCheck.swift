import Foundation
import PuggleDBKit

/// An error the fake AWS endpoint sends, with AWS’s own code, message and HTTP status.
struct StandInAWSError: Error, Hashable, Sendable {
    var code: String
    var message: String
    var status: Int

    init(code: String, message: String, status: Int = 400) {
        self.code = code
        self.message = message
        self.status = status
    }
}

/// The two ways AWS’s services speak: the Query protocol (form bodies, XML replies: the RDS API, STS) and JSON 1.1
/// (AWS Secrets Manager). They name the same signature errors differently.
enum StandInAWSProtocol: Hashable, Sendable {
    case query
    case json

    /// The protocol a service speaks.
    init(service: String) {
        self = service == "secretsmanager" ? .json : .query
    }
}

/// Checks a request’s AWS Signature Version 4 as AWS would, with the stand-in’s test keys, and refuses with AWS’s codes:
/// a missing or malformed `Authorization`, an unknown access key or session token, a date more than 15 minutes off, or
/// a signature that doesn’t match. The service and region come from the credential scope. The `host` header is checked
/// as the service’s own endpoint (`rds.us-east-1.amazonaws.com`), which the client signs for even though the request
/// comes here.
struct StandInAWSRequestCheck: Sendable {
    let credentials: AWSCredentials

    /// How far a request’s date may be from the stand-in’s clock.
    static let allowedSkew: TimeInterval = 15 * 60

    init(credentials: AWSCredentials) {
        self.credentials = credentials
    }

    /// What the check found.
    enum Outcome: Sendable {
        case accepted(service: String, region: String)
        case refused(StandInAWSError, StandInAWSProtocol)
    }

    func check(_ request: StandInHTTPServer.Request, now: Date = Date()) -> Outcome {
        let guessed: StandInAWSProtocol = request.header("X-Amz-Target") != nil ? .json : .query
        guard let authorization = request.header("Authorization") else {
            return .refused(guessed == .json ? StandInAWSError(code: "MissingAuthenticationTokenException", message: "Missing Authentication Token")
                : StandInAWSError(code: "MissingAuthenticationToken", message: "Request is missing Authentication Token", status: 403), guessed)
        }
        let algorithm = "AWS4-HMAC-SHA256 "
        guard authorization.hasPrefix(algorithm) else {
            return .refused(Self.incomplete("Unsupported AWS ‘algorithm’; only AWS4-HMAC-SHA256 is accepted.", guessed), guessed)
        }
        var parts: [String: String] = [:]
        for piece in authorization.dropFirst(algorithm.count).split(separator: ",") {
            let pair = piece.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { parts[String(pair[0])] = String(pair[1]) }
        }
        guard let credential = parts["Credential"], let signedHeaders = parts["SignedHeaders"], let signature = parts["Signature"] else {
            return .refused(Self.incomplete("Authorization header requires ‘Credential’, ‘SignedHeaders’ and ‘Signature’ parameters.", guessed), guessed)
        }
        let scope = credential.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard scope.count == 5, scope[4] == "aws4_request" else {
            return .refused(Self.incomplete("Credential should be scoped correctly (AKID/date/region/service/aws4_request).", guessed), guessed)
        }
        let (region, service) = (scope[2], scope[3])
        let style = StandInAWSProtocol(service: service)
        guard scope[0] == credentials.accessKeyID, request.header("X-Amz-Security-Token") == nil else {
            let message = "The security token included in the request is invalid."
            return .refused(style == .json ? StandInAWSError(code: "UnrecognizedClientException", message: message)
                : StandInAWSError(code: "InvalidClientTokenId", message: message, status: 403), style)
        }
        guard let stamp = request.header("X-Amz-Date"), let date = AWSRequestSignature.date(fromAMZDate: stamp) else {
            return .refused(Self.incomplete("Authorization header requires existence of either a ‘X-Amz-Date’ or a ‘Date’ header.", style), style)
        }
        if now.timeIntervalSince(date) > Self.allowedSkew {
            let earliest = AWSRequestSignature.amzDate(now.addingTimeInterval(-Self.allowedSkew))
            return .refused(Self.mismatch("Signature expired: \(stamp) is now earlier than \(earliest) (\(AWSRequestSignature.amzDate(now)) - 15 min.)", style), style)
        }
        if date.timeIntervalSince(now) > Self.allowedSkew {
            let latest = AWSRequestSignature.amzDate(now.addingTimeInterval(Self.allowedSkew))
            return .refused(Self.mismatch("Signature not yet current: \(stamp) is still later than \(latest) (\(AWSRequestSignature.amzDate(now)) + 15 min.)", style), style)
        }
        let names = signedHeaders.split(separator: ";").map { String($0).lowercased() }
        var hosts = [AWSServiceEndpoints.realHost(service: service, region: region)]
        if service == "sts" { hosts.append("sts.amazonaws.com") }
        for host in hosts {
            var headers: [(name: String, value: String)] = []
            var complete = true
            for name in names {
                if name == "host" {
                    headers.append(("host", host))
                } else if let value = request.header(name) {
                    headers.append((name, value))
                } else {
                    complete = false
                }
            }
            guard complete else { break }
            let expected = AWSRequestSignature.authorization(method: request.method, path: request.path, query: request.query, headers: headers, body: request.body,
                                                             credentials: credentials, region: region, service: service, date: date)
            let expectedSignature = expected.components(separatedBy: "Signature=").last ?? ""
            if StandInScramble.matches(Array(expectedSignature.utf8), Array(signature.lowercased().utf8)) {
                return .accepted(service: service, region: region)
            }
        }
        return .refused(Self.mismatch("The request signature we calculated does not match the signature you provided. Check your AWS Secret Access Key "
            + "and signing method. Consult the service documentation for details.", style), style)
    }

    private static func incomplete(_ message: String, _ style: StandInAWSProtocol) -> StandInAWSError {
        StandInAWSError(code: style == .json ? "IncompleteSignatureException" : "IncompleteSignature", message: message)
    }

    private static func mismatch(_ message: String, _ style: StandInAWSProtocol) -> StandInAWSError {
        style == .json ? StandInAWSError(code: "InvalidSignatureException", message: message)
            : StandInAWSError(code: "SignatureDoesNotMatch", message: message, status: 403)
    }
}
