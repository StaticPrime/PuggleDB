import CryptoKit
import Foundation

/// AWS Signature Version 4, which MONGODB-AWS signs its `GetCallerIdentity` request with: the server hands the signed
/// request to AWS STS, which says whose credentials signed it, so the secret access key never leaves the Mac.
///
/// The canonical request lists the method, the path, the sorted query, the headers (names in lowercase, values
/// trimmed, sorted by name), the signed header names and the body's SHA-256. The signing key is an HMAC-SHA256 chain
/// from the secret access key over the date, the region, the service and "aws4_request"; it signs a string naming the
/// algorithm, the time, the scope and the canonical request's hash.
enum AWSSignatureV4 {
    static let algorithm = "AWS4-HMAC-SHA256"

    /// An HTTP request to sign.
    struct Request: Sendable {
        var method: String
        /// The path, such as "/".
        var path: String
        /// The query's parameters, not yet percent-encoded.
        var query: [(name: String, value: String)]
        var headers: [(name: String, value: String)]
        var body: [UInt8]

        init(method: String, path: String = "/", query: [(name: String, value: String)] = [], headers: [(name: String, value: String)], body: [UInt8] = []) {
            self.method = method
            self.path = path
            self.query = query
            self.headers = headers
            self.body = body
        }
    }

    /// Where and when a signature is valid: its credential scope.
    struct Scope: Hashable, Sendable {
        var date: Date
        var region: String
        var service: String

        /// "20150830/us-east-1/sts/aws4_request".
        var text: String { "\(AWSSignatureV4.dateStamp(date))/\(region)/\(service)/aws4_request" }
    }

    /// The `Authorization` header's value: the algorithm, the access key ID with the scope, the signed headers and the
    /// signature. The request's headers must already hold everything signed, `X-Amz-Date` included.
    static func authorization(for request: Request, accessKeyID: String, secretAccessKey: String, scope: Scope) -> String {
        let signature = signature(for: request, secretAccessKey: secretAccessKey, scope: scope)
        return "\(algorithm) Credential=\(accessKeyID)/\(scope.text), SignedHeaders=\(signedHeaders(request)), Signature=\(signature)"
    }

    /// The signature, in lowercase hex.
    static func signature(for request: Request, secretAccessKey: String, scope: Scope) -> String {
        let toSign = stringToSign(canonicalRequest: canonicalRequest(request), scope: scope)
        let key = signingKey(secretAccessKey: secretAccessKey, scope: scope)
        return hex(HMAC<SHA256>.authenticationCode(for: Array(toSign.utf8), using: key))
    }

    static func canonicalRequest(_ request: Request) -> String {
        [
            request.method.uppercased(),
            canonicalPath(request.path),
            canonicalQuery(request.query),
            canonicalHeaders(request).map { "\($0.name):\($0.value)\n" }.joined(),
            signedHeaders(request),
            hex(SHA256.hash(data: request.body)),
        ].joined(separator: "\n")
    }

    static func stringToSign(canonicalRequest: String, scope: Scope) -> String {
        [algorithm, amzDate(scope.date), scope.text, hex(SHA256.hash(data: Array(canonicalRequest.utf8)))].joined(separator: "\n")
    }

    /// The header names that are signed: every header of the request, in lowercase, sorted, separated by semicolons.
    static func signedHeaders(_ request: Request) -> String {
        canonicalHeaders(request).map(\.name).joined(separator: ";")
    }

    /// `X-Amz-Date`'s format: "20150830T123600Z", in UTC.
    static func amzDate(_ date: Date) -> String {
        let parts = utcParts(date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second)
    }

    /// The scope's date: "20150830", in UTC.
    static func dateStamp(_ date: Date) -> String {
        let parts = utcParts(date)
        return String(format: "%04d%02d%02d", parts.year, parts.month, parts.day)
    }

    // MARK: Pieces

    private static func signingKey(secretAccessKey: String, scope: Scope) -> SymmetricKey {
        var key = SymmetricKey(data: Array("AWS4\(secretAccessKey)".utf8))
        for part in [dateStamp(scope.date), scope.region, scope.service, "aws4_request"] {
            key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: Array(part.utf8), using: key))
        }
        return key
    }

    /// Names in lowercase; values trimmed, with runs of spaces made one; a name given more than once has its values
    /// joined with commas in order. Sorted by name.
    private static func canonicalHeaders(_ request: Request) -> [(name: String, value: String)] {
        var values: [String: [String]] = [:]
        for header in request.headers {
            let name = header.name.lowercased().trimmingCharacters(in: .whitespaces)
            let value = header.value.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            values[name, default: []].append(value)
        }
        return values.keys.sorted().map { ($0, values[$0, default: []].joined(separator: ",")) }
    }

    /// Each path segment percent-encoded; "/" when there's none.
    private static func canonicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return "/" }
        return path.split(separator: "/", omittingEmptySubsequences: false).map { uriEncode(String($0)) }.joined(separator: "/")
    }

    /// Parameters percent-encoded, sorted by name then value, as `name=value` joined with `&`.
    private static func canonicalQuery(_ query: [(name: String, value: String)]) -> String {
        let encoded: [(name: String, value: String)] = query.map { (uriEncode($0.name), uriEncode($0.value)) }
        let sorted = encoded.sorted { lhs, rhs in lhs.name == rhs.name ? lhs.value < rhs.value : lhs.name < rhs.name }
        return sorted.map { "\($0.name)=\($0.value)" }.joined(separator: "&")
    }

    /// RFC 3986 encoding with uppercase hex: everything but letters, digits, `-`, `.`, `_` and `~`. The same as
    /// connection strings'.
    private static func uriEncode(_ text: String) -> String {
        PercentEncoding.encode(text)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func utcParts(_ date: Date) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return (parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1, parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
