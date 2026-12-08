import Foundation
import PuggleDBKit

/// An error the fake AWS endpoint sends, with AWS’s own code, message and HTTP status.
package struct StandInAWSError: Error, Hashable, Sendable {
    package var code: String
    package var message: String
    package var status: Int

    package init(code: String, message: String, status: Int = 400) {
        self.code = code
        self.message = message
        self.status = status
    }
}

/// The two ways AWS’s services speak: the Query protocol (form bodies, XML replies: the RDS API, STS) and JSON 1.1
/// (AWS Secrets Manager). They name the same signature errors differently.
package enum StandInAWSProtocol: Hashable, Sendable {
    case query
    case json

    /// The protocol a service speaks.
    init(service: String) {
        self = service == "secretsmanager" ? .json : .query
    }

    /// The protocol a service speaks, when `jsonServices` are the ones that speak JSON.
    package init(service: String, jsonServices: Set<String>) {
        self = jsonServices.contains(service) ? .json : .query
    }
}

/// Temporary keys a request check takes besides the long-term ones, as AWS STS issues them: each with the session
/// token that must come with it, and when it stops working.
package struct StandInAWSTemporaryKey: Sendable {
    /// The keys and their session token.
    package var credentials: AWSCredentials
    package var expiration: Date

    package init(credentials: AWSCredentials, expiration: Date) {
        self.credentials = credentials
        self.expiration = expiration
    }
}

/// Checks a request’s AWS Signature Version 4 as AWS would, with the stand-in’s test keys, and refuses with AWS’s codes:
/// a missing or malformed `Authorization`, an unknown access key or session token, a date more than 15 minutes off, or
/// a signature that doesn’t match. The service and region come from the credential scope. The `host` header is checked
/// as the service’s own endpoint (`rds.us-east-1.amazonaws.com`), which the client signs for even though the request
/// comes here.
///
/// By default only the long-term test keys sign, and only AWS Secrets Manager speaks JSON. The Redshift stand-in adds
/// the JSON services it plays (`jsonServices`) and STS's temporary keys (`temporaryKeys`): a request signed with one
/// must carry its session token, and an expired one is refused with ExpiredToken. The DynamoDB stand-in also takes a
/// second account's long-term keys (`otherKeys`), names the hosts a signature may be made for (`hostCandidates`: its
/// FIPS, dual-stack, account-based, Streams and VPC endpoint names) and may change how far off a date may be
/// (`window`); `inspect` says which host a signature was made for.
package struct StandInAWSRequestCheck: Sendable {
    let credentials: AWSCredentials
    /// The services whose errors are named the JSON way.
    package var jsonServices: Set<String> = ["secretsmanager"]
    /// The temporary key with an access key ID, when there is one; nil takes none, so every session token is refused.
    package var temporaryKeys: (@Sendable (String) -> StandInAWSTemporaryKey?)?
    /// Other long-term keys it takes besides `credentials`, by access key ID; nil takes none.
    package var otherKeys: (@Sendable (String) -> AWSCredentials?)?
    /// The hosts a request's signature may be made for, given the credential scope's service and region, tried in
    /// order; nil (or an empty list) for the service's own endpoint, and `sts.amazonaws.com` for AWS STS.
    package var hostCandidates: (@Sendable (_ service: String, _ region: String, _ request: StandInHTTPServer.Request) -> [String])?
    /// How far a request's date may be from the stand-in's clock: 15 minutes unless set.
    package var window: TimeInterval = Self.allowedSkew

    /// How far a request’s date may be from the stand-in’s clock.
    static let allowedSkew: TimeInterval = 15 * 60

    package init(credentials: AWSCredentials) {
        self.credentials = credentials
    }

    package init(credentials: AWSCredentials, jsonServices: Set<String>, temporaryKeys: (@Sendable (String) -> StandInAWSTemporaryKey?)?) {
        self.credentials = credentials
        self.jsonServices = jsonServices
        self.temporaryKeys = temporaryKeys
    }

    /// What the check found.
    enum Outcome: Sendable {
        case accepted(service: String, region: String)
        case refused(StandInAWSError, StandInAWSProtocol)
    }

    /// What the check found, with the keys that signed an accepted request.
    package enum Verdict: Sendable {
        case accepted(service: String, region: String, signer: AWSCredentials)
        case refused(StandInAWSError, StandInAWSProtocol)
    }

    func check(_ request: StandInHTTPServer.Request, now: Date = Date()) -> Outcome {
        switch verify(request, now: now) {
        case .accepted(let service, let region, _): .accepted(service: service, region: region)
        case .refused(let error, let style): .refused(error, style)
        }
    }

    /// What `inspect` found: the verdict, and for an accepted request the host its signature was made for.
    package struct Inspection: Sendable {
        package var verdict: Verdict
        /// The host the signature names ("dynamodb-fips.us-east-1.amazonaws.com"); nil when it was refused.
        package var host: String?
    }

    /// Checks `request`'s signature and says which keys signed it and which host the signature was made for.
    package func inspect(_ request: StandInHTTPServer.Request, now: Date = Date()) -> Inspection {
        var host: String?
        let verdict = verify(request, now: now) { host = $0 }
        return Inspection(verdict: verdict, host: host)
    }

    /// Checks `request`'s signature and says which keys signed it; `matched` hears the host an accepted signature was
    /// made for.
    package func verify(_ request: StandInHTTPServer.Request, now: Date = Date(), matched: ((String) -> Void)? = nil) -> Verdict {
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
        let style = StandInAWSProtocol(service: service, jsonServices: jsonServices)
        let token = request.header("X-Amz-Security-Token")
        let signer: AWSCredentials
        if scope[0] == credentials.accessKeyID, token == nil {
            signer = credentials
        } else if token == nil, let other = otherKeys?(scope[0]) {
            signer = other
        } else if let token, let key = temporaryKeys?(scope[0]), key.credentials.sessionToken == token {
            guard now < key.expiration else {
                let message = "The security token included in the request is expired"
                return .refused(style == .json ? StandInAWSError(code: "ExpiredTokenException", message: message)
                    : StandInAWSError(code: "ExpiredToken", message: message, status: 403), style)
            }
            signer = key.credentials
        } else {
            let message = "The security token included in the request is invalid."
            return .refused(style == .json ? StandInAWSError(code: "UnrecognizedClientException", message: message)
                : StandInAWSError(code: "InvalidClientTokenId", message: message, status: 403), style)
        }
        guard let stamp = request.header("X-Amz-Date"), let date = AWSRequestSignature.date(fromAMZDate: stamp) else {
            return .refused(Self.incomplete("Authorization header requires existence of either a ‘X-Amz-Date’ or a ‘Date’ header.", style), style)
        }
        let minutes = Int((window / 60).rounded())
        if now.timeIntervalSince(date) > window {
            let earliest = AWSRequestSignature.amzDate(now.addingTimeInterval(-window))
            return .refused(Self.mismatch("Signature expired: \(stamp) is now earlier than \(earliest) (\(AWSRequestSignature.amzDate(now)) - \(minutes) min.)", style), style)
        }
        if date.timeIntervalSince(now) > window {
            let latest = AWSRequestSignature.amzDate(now.addingTimeInterval(window))
            return .refused(Self.mismatch("Signature not yet current: \(stamp) is still later than \(latest) (\(AWSRequestSignature.amzDate(now)) + \(minutes) min.)", style), style)
        }
        let names = signedHeaders.split(separator: ";").map { String($0).lowercased() }
        var hosts = hostCandidates?(service, region, request) ?? []
        if hosts.isEmpty {
            hosts = [AWSServiceEndpoints.realHost(service: service, region: region)]
            if service == "sts" { hosts.append("sts.amazonaws.com") }
        }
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
                                                             credentials: signer, region: region, service: service, date: date)
            let expectedSignature = expected.components(separatedBy: "Signature=").last ?? ""
            if StandInScramble.matches(Array(expectedSignature.utf8), Array(signature.lowercased().utf8)) {
                matched?(host)
                return .accepted(service: service, region: region, signer: signer)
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
